/**
 * The API on a laptop: `npm run dev`. A Postgres inside Node (PGlite) with the
 * real migrations, files in memory, live connections over plain WebSockets and
 * /v1/auth/dev to sign in without Apple or Google. Nothing is kept when it stops.
 */

import { createHash } from 'node:crypto'
import type { Server } from 'node:http'
import { serve } from '@hono/node-server'
import { WebSocketServer, type WebSocket } from 'ws'
import { createApp, type Deps } from './app.ts'
import type { Presence } from './inbox.ts'
import type { Live, LiveEvent } from './live.ts'
import { MemoryStorage } from './storage.ts'
import { LocalDb } from '../tests/db.ts'

/** What the Inbox object does in production, in one process: numbered events, presence and its watchers. */
class DevLive implements Live {
  private readonly sockets = new Map<string, Set<WebSocket>>()
  private readonly seq = new Map<string, number>()
  private readonly lastSeen = new Map<string, number>()
  private readonly watchers = new Map<string, Map<string, number>>()

  async deliver(userId: string, events: LiveEvent[], transient = false): Promise<void> {
    for (const event of events) {
      let frame = event
      if (!transient) {
        const next = (this.seq.get(userId) ?? 0) + 1
        this.seq.set(userId, next)
        frame = { ...event, seq: next }
      }
      for (const socket of this.sockets.get(userId) ?? []) socket.send(JSON.stringify(frame))
    }
  }

  async presence(userId: string, watcher: string | null): Promise<Presence> {
    if (watcher) {
      const list = this.watchers.get(userId) ?? new Map<string, number>()
      list.set(watcher, Date.now() + 120_000)
      this.watchers.set(userId, list)
    }
    const online = (this.sockets.get(userId)?.size ?? 0) > 0
    const seen = this.lastSeen.get(userId)
    return { online, lastSeenAt: online || seen === undefined ? null : new Date(seen).toISOString() }
  }

  async connect(): Promise<Response> {
    return Response.json({ error: 'Se esperaba una conexión WebSocket.' }, { status: 426 })
  }

  async forget(userId: string): Promise<void> {
    for (const socket of this.sockets.get(userId) ?? []) socket.close()
    for (const map of [this.sockets, this.seq, this.lastSeen, this.watchers]) map.delete(userId)
  }

  attach(userId: string, socket: WebSocket) {
    const open = this.sockets.get(userId) ?? new Set<WebSocket>()
    const wasOnline = open.size > 0
    open.add(socket)
    this.sockets.set(userId, open)
    socket.send(JSON.stringify({ type: 'ready', seq: this.seq.get(userId) ?? 0 }))
    if (!wasOnline) this.announce(userId, true)
    socket.on('message', (data) => {
      if (String(data) === '{"type":"ping"}') socket.send('{"type":"pong"}')
    })
    socket.on('close', () => {
      open.delete(socket)
      if (open.size === 0 && this.sockets.get(userId) === open) {
        this.lastSeen.set(userId, Date.now())
        this.announce(userId, false)
      }
    })
  }

  private announce(userId: string, online: boolean) {
    const event = { type: 'presence', userId, online, lastSeenAt: online ? null : new Date().toISOString() }
    for (const [watcher, until] of this.watchers.get(userId) ?? []) {
      if (until > Date.now()) void this.deliver(watcher, [event], true)
    }
  }
}

const db = await LocalDb.create()
const live = new DevLive()
const deps: Deps = {
  db,
  storage: new MemoryStorage(),
  live,
  env: { DEV_LOGIN: '1', CONTACT_EMAIL: process.env.CONTACT_EMAIL, PASSKEY_RP_ID: process.env.PASSKEY_RP_ID },
  defer: (work) => void work.catch((error) => console.error(error)),
}
const port = Number(process.env.PORT ?? 8787)
// HOST=0.0.0.0 lets a real phone on the same Wi-Fi reach it.
const hostname = process.env.HOST ?? '127.0.0.1'
const server = serve({ fetch: createApp(() => deps).fetch, port, hostname }) as Server

const sockets = new WebSocketServer({ noServer: true })
server.on('upgrade', (request, socket, head) => {
  const refuse = () => {
    socket.write('HTTP/1.1 401 Unauthorized\r\n\r\n')
    socket.destroy()
  }
  const token = (request.headers.authorization ?? '').replace(/^Bearer /, '').trim()
  if (!request.url?.startsWith('/v1/live') || token.length < 20) return refuse()
  const sid = createHash('sha256').update(token).digest('hex')
  db.call<{ user: { id: string } }>('cx_me', { p_sid: sid, p_ttl_s: 7_776_000 })
    .then((me) => sockets.handleUpgrade(request, socket, head, (ws) => live.attach(me.user.id, ws)))
    .catch(refuse)
})

console.log(`Connectify API en http://${hostname}:${port} (datos en memoria)`)
