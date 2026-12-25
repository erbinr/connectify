/**
 * Inbox: one Durable Object per account (idFromName(userId)).
 *
 * It holds that account's open WebSockets with the hibernation API, so it sleeps
 * between events and costs nothing while idle. The Worker authenticates the request
 * and forwards the upgrade here; after each change it posts the events of that
 * change (a message, a receipt, a request...) to the object of every account
 * involved. The object numbers them (`seq`) so an app that sees a jump knows it
 * missed something and reloads. Postgres stays the source of truth.
 *
 * It also knows whether the account is online, and tells the accounts that are
 * looking at it (an open chat) when that changes.
 *
 * Plain class (no `cloudflare:workers` import) so it runs under vitest with a fake state.
 */

export const INBOX_ORIGIN = 'https://inbox.internal'
/** Header the Worker sets with the account id. Client headers never reach the object. */
export const OWNER_HEADER = 'x-connectify-owner'
/** How long a presence watch lasts; the watcher renews it while the chat is open. */
export const WATCH_MS = 2 * 60 * 1000
export const MAX_EVENTS_PER_NOTIFY = 60
const MAX_WATCHERS = 50
/** The app pings every 25 s. A socket not heard for this long is a leftover. */
export const STALE_SOCKET_MS = 70_000
export const PING = JSON.stringify({ type: 'ping' })
export const PONG = JSON.stringify({ type: 'pong' })

const SEQ_KEY = 'seq'
const OWNER_KEY = 'owner'
const WATCHERS_KEY = 'watchers'
const LAST_SEEN_KEY = 'lastSeen'

export type InboxSocket = {
  send(data: string): void
  close(code?: number, reason?: string): void
  serializeAttachment?(value: unknown): void
  deserializeAttachment?(): unknown
}

export type InboxState = {
  acceptWebSocket(socket: InboxSocket): void
  getWebSockets(): InboxSocket[]
  setWebSocketAutoResponse?(pair: unknown): void
  getWebSocketAutoResponseTimestamp?(socket: InboxSocket): Date | null
  storage: {
    get<T>(key: string): Promise<T | undefined>
    put<T>(key: string, value: T): Promise<void>
    deleteAll(): Promise<void>
  }
}

export type InboxStub = { fetch(input: Request | string, init?: RequestInit): Promise<Response> }
export type InboxNamespace = { idFromName(name: string): unknown; get(id: unknown): InboxStub }
export type Presence = { online: boolean; lastSeenAt: string | null }

type PairCtor = new () => { 0: InboxSocket; 1: InboxSocket }
type AutoResponseCtor = new (request: string, response: string) => unknown
type SocketNote = { openedAt: number }
type Watchers = Record<string, number>
type InboxEnv = { INBOX?: InboxNamespace; SUPABASE_URL?: string; SUPABASE_SERVICE_ROLE_KEY?: string }

export class Inbox {
  private readonly state: InboxState
  private readonly env: InboxEnv | null

  constructor(state: InboxState, env?: unknown) {
    this.state = state
    this.env = (env as InboxEnv | undefined) ?? null
    // Cloudflare answers the app's heartbeat itself: no wake-up, no request billed.
    const AutoResponse = (globalThis as { WebSocketRequestResponsePair?: AutoResponseCtor }).WebSocketRequestResponsePair
    if (AutoResponse && state.setWebSocketAutoResponse) state.setWebSocketAutoResponse(new AutoResponse(PING, PONG))
  }

  async fetch(request: Request): Promise<Response> {
    const { pathname } = new URL(request.url)
    if (pathname === '/connect') return this.connect(request)
    if (pathname === '/notify' && request.method === 'POST') return this.notify(request)
    if (pathname === '/watch' && request.method === 'POST') return this.watch(request)
    if (pathname === '/forget' && request.method === 'POST') return this.forget()
    if (pathname === '/presence') return Response.json(await this.presence())
    return new Response('Not found', { status: 404 })
  }

  private async connect(request: Request): Promise<Response> {
    if (request.headers.get('upgrade')?.toLowerCase() !== 'websocket') {
      return Response.json({ error: 'Se esperaba una conexión WebSocket.' }, { status: 426 })
    }
    const Pair = (globalThis as { WebSocketPair?: PairCtor }).WebSocketPair
    if (!Pair) return Response.json({ error: 'WebSocket no disponible en este runtime.' }, { status: 501 })
    const owner = request.headers.get(OWNER_HEADER)
    if (owner) await this.state.storage.put(OWNER_KEY, owner)
    const pair = new Pair()
    const wasOnline = this.liveSockets().length > 0
    this.state.acceptWebSocket(pair[1])
    try {
      pair[1].serializeAttachment?.({ openedAt: Date.now() } satisfies SocketNote)
    } catch {
      // Without the note the socket counts as just opened.
    }
    if (!wasOnline) await this.announce(true)
    const seq = (await this.state.storage.get<number>(SEQ_KEY)) ?? 0
    pair[1].send(JSON.stringify({ type: 'ready', seq }))
    return this.upgradeResponse(pair[0])
  }

  /** Separate so tests can check the handshake: Node's Response rejects status 101. */
  protected upgradeResponse(client: InboxSocket): Response {
    return new Response(null, { status: 101, webSocket: client } as ResponseInit)
  }

  /** Body: {events: [...], transient?: true}. Transient ones (typing, presence) get no number: missing one does not matter. */
  private async notify(request: Request): Promise<Response> {
    const body = (await request.json().catch(() => null)) as { events?: unknown; transient?: unknown } | null
    const events = Array.isArray(body?.events) ? body.events.filter(isEvent).slice(0, MAX_EVENTS_PER_NOTIFY) : []
    if (events.length === 0) return Response.json({ delivered: 0 })
    let frames: string[]
    if (body?.transient === true) {
      frames = events.map((event) => JSON.stringify(event))
    } else {
      let seq = (await this.state.storage.get<number>(SEQ_KEY)) ?? 0
      frames = events.map((event) => JSON.stringify({ ...event, seq: ++seq }))
      await this.state.storage.put(SEQ_KEY, seq)
    }
    let delivered = 0
    for (const socket of this.state.getWebSockets()) {
      try {
        for (const frame of frames) socket.send(frame)
        delivered += 1
      } catch {
        try {
          socket.close(1011, 'send failed')
        } catch {
          // already gone
        }
      }
    }
    return Response.json({ delivered })
  }

  /** Sockets that count as a person being there: heard within the last 70 s. */
  private liveSockets(now = Date.now()): InboxSocket[] {
    return this.state.getWebSockets().filter((socket) => {
      const pinged = this.state.getWebSocketAutoResponseTimestamp?.(socket)?.getTime() ?? 0
      let opened = 0
      try {
        opened = (socket.deserializeAttachment?.() as SocketNote | undefined)?.openedAt ?? 0
      } catch {
        opened = 0
      }
      const heard = Math.max(pinged, opened)
      // Without either stamp (tests, old runtimes) an open socket counts.
      return heard === 0 || now - heard < STALE_SOCKET_MS
    })
  }

  private async presence(): Promise<Presence> {
    const online = this.liveSockets().length > 0
    const lastSeen = (await this.state.storage.get<number>(LAST_SEEN_KEY)) ?? null
    return { online, lastSeenAt: online || lastSeen === null ? null : new Date(lastSeen).toISOString() }
  }

  /** Body: {watcher}. That account hears about this one coming and going for the next two minutes. */
  private async watch(request: Request): Promise<Response> {
    const body = (await request.json().catch(() => null)) as { watcher?: unknown } | null
    const now = Date.now()
    if (typeof body?.watcher === 'string' && /^[0-9a-f-]{36}$/i.test(body.watcher)) {
      const watchers = await this.freshWatchers(now)
      if (watchers[body.watcher] !== undefined || Object.keys(watchers).length < MAX_WATCHERS) {
        watchers[body.watcher] = now + WATCH_MS
        await this.state.storage.put(WATCHERS_KEY, watchers)
      }
    }
    return Response.json(await this.presence())
  }

  private async freshWatchers(now: number): Promise<Watchers> {
    const stored = (await this.state.storage.get<Watchers>(WATCHERS_KEY)) ?? {}
    return Object.fromEntries(Object.entries(stored).filter(([, until]) => until > now))
  }

  private async announce(online: boolean): Promise<void> {
    const owner = await this.state.storage.get<string>(OWNER_KEY)
    const namespace = this.env?.INBOX
    if (!owner || !namespace) return
    const watchers = Object.keys(await this.freshWatchers(Date.now()))
    const event = { type: 'presence', userId: owner, online, lastSeenAt: online ? null : new Date().toISOString() }
    await Promise.allSettled(
      watchers.map((watcher) =>
        namespace.get(namespace.idFromName(watcher)).fetch(`${INBOX_ORIGIN}/notify`, {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ events: [event], transient: true }),
        }),
      ),
    )
  }

  /** "Last seen" lives in the profile, so friends get it with the rest of the account. */
  private async recordSeen(): Promise<void> {
    const owner = await this.state.storage.get<string>(OWNER_KEY)
    const url = this.env?.SUPABASE_URL
    const key = this.env?.SUPABASE_SERVICE_ROLE_KEY
    if (!owner || !url || !key) return
    const response = await fetch(`${url.replace(/\/+$/, '')}/rest/v1/rpc/cx_seen`, {
      method: 'POST',
      headers: { apikey: key, authorization: `Bearer ${key}`, 'content-type': 'application/json' },
      body: JSON.stringify({ p_user: owner }),
      signal: AbortSignal.timeout(8000),
    })
    await response.body?.cancel()
  }

  // Hibernation handlers. The app's "ping" never gets here: the runtime answers it.
  async webSocketMessage(): Promise<void> {}

  async webSocketClose(socket: InboxSocket): Promise<void> {
    await this.gone(socket)
  }

  async webSocketError(socket: InboxSocket): Promise<void> {
    await this.gone(socket)
  }

  /** The account was deleted: nothing of it stays here, nor any phone still listening. */
  private async forget(): Promise<Response> {
    await this.state.storage.deleteAll()
    for (const socket of this.state.getWebSockets()) {
      try {
        socket.close(1000, 'account deleted')
      } catch {
        // already closed
      }
    }
    return Response.json({ ok: true })
  }

  private async gone(socket: InboxSocket): Promise<void> {
    try {
      socket.close(1000, 'bye')
    } catch {
      // already closed
    }
    const others = this.liveSockets().filter((other) => other !== socket)
    if (others.length > 0) return
    // Without an owner the account was deleted while this socket was open: nothing to note.
    if (!(await this.state.storage.get<string>(OWNER_KEY))) return
    await this.state.storage.put(LAST_SEEN_KEY, Date.now())
    await Promise.allSettled([this.announce(false), this.recordSeen()])
  }
}

function isEvent(value: unknown): value is { type: string } {
  return typeof value === 'object' && value !== null && typeof (value as { type?: unknown }).type === 'string'
}
