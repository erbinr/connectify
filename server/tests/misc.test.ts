import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { apnsRequest, apnsUrl, ApnsError, isDeadDevice, MAX_PAYLOAD_BYTES, resetApnsTokenForTests } from '../src/apns.ts'
import { Inbox, OWNER_HEADER, PING, STALE_SOCKET_MS, type InboxSocket, type InboxState } from '../src/inbox.ts'
import { stripJpegMetadata } from '../src/jpeg.ts'
import { migrationFiles } from './db.ts'
import { World } from './harness.ts'

describe('migraciones', () => {
  it('siguen el formato <timestamp>_connectify_<NNNN>_<nombre>.sql, en orden y sin repetir', () => {
    const pattern = /^(\d{14})_connectify_(\d{4})_[a-z0-9_]+\.sql$/
    const files = migrationFiles()
    for (const file of files) expect(file).toMatch(pattern)
    // Two branches can take a number each, so one may be missing for a while.
    const numbers = files.map((file) => Number(pattern.exec(file)![2]))
    expect(numbers).toEqual([...new Set(numbers)].sort((a, b) => a - b))
    expect(new Set(files.map((file) => file.slice(0, 14))).size).toBe(files.length)
  })
})

describe('páginas públicas y avisos', () => {
  let world: World
  beforeAll(async () => {
    world = await World.create({ CONTACT_EMAIL: 'hola@example.com' })
  })
  afterAll(() => world.close())

  it('privacidad, normas y soporte se sirven sin sesión, con el correo de contacto y sin scripts', async () => {
    for (const path of ['/', '/privacidad', '/normas', '/soporte']) {
      const response = await world.request('GET', path)
      const html = await response.text()
      expect(response.status, path).toBe(200)
      expect(response.headers.get('content-type')).toContain('text/html')
      expect(html).toContain('mailto:hola@example.com')
      expect(html).not.toMatch(/<script|https?:\/\/(?!$)/)
    }
    const privacy = await (await world.request('GET', '/privacidad')).text()
    for (const claim of ['cifran en tu teléfono', 'No guardamos tu ubicación', 'Eliminar cuenta', '13 años', 'Supabase', 'Cloudflare']) expect(privacy).toContain(claim)
    const terms = await (await world.request('GET', '/normas')).text()
    for (const claim of ['No hay tolerancia', 'bloquear', 'denunciar', '24 horas']) expect(terms).toContain(claim)
  })

  it('la política no promete lo que la base de datos no cumple: no hay columnas de ubicación, IP ni EXIF', async () => {
    const columns = await world.db.pg.query<{ column_name: string }>(`select column_name from information_schema.columns where table_schema = 'public'`)
    for (const { column_name } of columns.rows) expect(column_name).not.toMatch(/(^|_)(ip|lat|lng|latitude|longitude|location|city|country|exif|gps|user_agent)(_|$)/)
  })

  it('/config dice la edad mínima y los límites, sin sesión', async () => {
    expect(await world.api('GET', '/v1/config')).toMatchObject({ minAge: 13, contactEmail: 'hola@example.com', maxBlobBytes: 25 * 1024 * 1024 })
  })

  it('la limpieza diaria borra sesiones caducadas y archivos que nunca se enviaron', async () => {
    const a = await world.person('limpia')
    const { id: orphan } = await world.api('POST', '/v1/media', { token: a.token, bytes: new Uint8Array(10).fill(1) })
    const { id: recent } = await world.api('POST', '/v1/media', { token: a.token, bytes: new Uint8Array(10).fill(2) })
    await world.db.pg.query(`update public.media set created_at = now() - interval '2 days' where id = $1`, [orphan])
    await world.db.pg.query(`insert into public.sessions (token_hash, user_id, expires_at) values ('vieja', $1, now() - interval '1 day')`, [a.id])
    const result = await world.db.call<{ deletePaths: string[] }>('cx_purge', {})
    expect(result.deletePaths).toEqual([`blobs/${a.id}/${orphan}`])
    expect((await world.db.pg.query('select 1 from public.media where id = $1', [recent])).rows).toHaveLength(1)
    expect((await world.db.pg.query(`select 1 from public.sessions where token_hash = 'vieja'`)).rows).toHaveLength(0)
    expect((await world.api('GET', '/v1/me', { token: a.token })).user.id).toBe(a.id)
  })

  it('un error del servidor queda en el registro con el punto exacto', async () => {
    const a = await world.person('errores')
    world.storage.put = async () => {
      throw new Error('bucket caído')
    }
    expect((await world.refused('POST', '/v1/media', { token: a.token, bytes: new Uint8Array(10) })).status).toBe(500)
    const logs = await world.db.pg.query<{ point: string; message: string }>('select point, message from public.error_logs')
    expect(logs.rows).toEqual([{ point: 'POST /v1/media', message: 'bucket caído' }])
  })
})

describe('avisos de Apple', () => {
  const notice = { title: 'Ana', body: 'Nuevo mensaje', threadId: 'chat-1', data: { kind: 'message', conversationId: 'chat-1', ciphertext: 'abc' } }

  it('lleva texto genérico, el mensaje cifrado y permiso para que la app lo descifre', () => {
    resetApnsTokenForTests()
    const { headers, body } = apnsRequest(notice, 'com.example.connectify', 1_000_000)
    expect(headers).toMatchObject({ 'apns-topic': 'com.example.connectify', 'apns-push-type': 'alert', 'apns-priority': '10', 'apns-expiration': String(1000 + 43200) })
    expect(JSON.parse(body)).toEqual({
      aps: { alert: { title: 'Ana', body: 'Nuevo mensaje' }, sound: 'default', 'thread-id': 'chat-1', 'mutable-content': 1 },
      kind: 'message',
      conversationId: 'chat-1',
      ciphertext: 'abc',
    })
  })

  it('si no cabe en 4 KB, va sin el mensaje y la app lo pide', () => {
    const { body } = apnsRequest({ ...notice, data: { ...notice.data, ciphertext: 'x'.repeat(5000) } }, 'topic')
    expect(new TextEncoder().encode(body).length).toBeLessThan(MAX_PAYLOAD_BYTES)
    expect(JSON.parse(body)).not.toHaveProperty('ciphertext')
    expect(JSON.parse(body).conversationId).toBe('chat-1')
  })

  it('distingue producción de pruebas y los dispositivos que ya no existen', () => {
    expect(apnsUrl({ token: 'ab12', sandbox: false })).toBe('https://api.push.apple.com/3/device/ab12')
    expect(apnsUrl({ token: 'ab12', sandbox: true })).toBe('https://api.sandbox.push.apple.com/3/device/ab12')
    expect(isDeadDevice(new ApnsError(410, 'Unregistered'))).toBe(true)
    expect(isDeadDevice(new ApnsError(400, 'BadDeviceToken'))).toBe(true)
    expect(isDeadDevice(new ApnsError(429, 'TooManyRequests'))).toBe(false)
  })

  it('registrar el dispositivo lo deja listo para avisar, y pasa de una cuenta a otra si cambia de manos', async () => {
    const world = await World.create()
    const a = await world.person('push_a')
    const b = await world.person('push_b')
    const token = 'ab'.repeat(32)
    await world.api('POST', '/v1/push', { token: a.token, body: { token: token.toUpperCase(), kind: 'alert', sandbox: true } })
    expect((await world.refused('POST', '/v1/push', { token: a.token, body: { token: 'no-hex' } })).code).toBe('invalid_token')
    const targets = async (id: string) => (await world.db.call<any>('cx_push_targets', { p_user_ids: [id], p_from: b.id })).devices
    expect(await targets(a.id)).toEqual([{ userId: a.id, token, sandbox: true }])
    await world.api('POST', '/v1/push', { token: b.token, body: { token, kind: 'alert' } })
    expect(await targets(a.id)).toEqual([])
    expect(await targets(b.id)).toEqual([{ userId: b.id, token, sandbox: false }])
    // Signing out takes that phone's notices with it.
    await world.api('POST', '/v1/sign-out', { token: b.token })
    expect(await targets(b.id)).toEqual([])
    await world.close()
  })
})

describe('foto de perfil', () => {
  it('no acepta lo que no es un JPEG entero', () => {
    expect(stripJpegMetadata(new Uint8Array([0x89, 0x50, 0x4e, 0x47]))).toBeNull()
    expect(stripJpegMetadata(new Uint8Array([0xff, 0xd8, 0xff, 0xe1, 0xff, 0xff]))).toBeNull()
    expect(stripJpegMetadata(new Uint8Array([0xff, 0xd8, 0xff, 0xd9]))).toBeNull()
  })

  it('conserva el perfil de color y quita lo demás', () => {
    const segment = (marker: number, data: Buffer) => Buffer.concat([Buffer.from([0xff, marker, (data.length + 2) >> 8, (data.length + 2) & 0xff]), data])
    const jpeg = Buffer.concat([
      Buffer.from([0xff, 0xd8]),
      segment(0xe2, Buffer.from('ICC_PROFILE\0\x01\x01perfil-p3', 'latin1')),
      segment(0xe2, Buffer.from('MPF\0datos-de-otra-foto', 'latin1')),
      segment(0xe1, Buffer.from('http://ns.adobe.com/xap/1.0/\0<x:xmpmeta>casa</x:xmpmeta>', 'latin1')),
      segment(0xed, Buffer.from('Photoshop 3.0\0iptc-autor', 'latin1')),
      segment(0xda, Buffer.from([0])),
      Buffer.from([1, 0xff, 0xd9]),
    ])
    const clean = Buffer.from(stripJpegMetadata(new Uint8Array(jpeg))!)
    expect(clean.includes('perfil-p3')).toBe(true)
    for (const gone of ['otra-foto', 'xmpmeta', 'iptc-autor']) expect(clean.includes(gone)).toBe(false)
  })
})

describe('Inbox', () => {
  class FakeSocket implements InboxSocket {
    sent: string[] = []
    closed = false
    note: unknown
    send(data: string) {
      if (this.closed) throw new Error('closed')
      this.sent.push(data)
    }
    close() {
      this.closed = true
    }
    serializeAttachment(value: unknown) {
      this.note = value
    }
    deserializeAttachment() {
      return this.note
    }
  }

  function fakeState() {
    const sockets: FakeSocket[] = []
    const store = new Map<string, unknown>()
    const state: InboxState = {
      acceptWebSocket: (socket) => void sockets.push(socket as FakeSocket),
      getWebSockets: () => sockets.filter((socket) => !socket.closed),
      storage: { get: async <T,>(key: string) => store.get(key) as T | undefined, put: async (key, value) => void store.set(key, value), deleteAll: async () => store.clear() },
    }
    return { state, sockets, store }
  }

  class TestInbox extends Inbox {
    protected override upgradeResponse(): Response {
      return new Response(null, { status: 200 })
    }
  }

  const notify = (inbox: Inbox, events: unknown[], transient = false) =>
    inbox.fetch(new Request('https://inbox.internal/notify', { method: 'POST', body: JSON.stringify({ events, transient }) }))

  function withPair<T>(run: () => Promise<T>): Promise<T> {
    const scope = globalThis as { WebSocketPair?: unknown }
    scope.WebSocketPair = class {
      0 = new FakeSocket()
      1 = new FakeSocket()
    }
    return run().finally(() => delete scope.WebSocketPair)
  }

  const connect = (inbox: Inbox, owner: string) => inbox.fetch(new Request('https://inbox.internal/connect', { headers: { upgrade: 'websocket', [OWNER_HEADER]: owner } }))

  it('numera los eventos, no numera los pasajeros y saluda con el último número', async () => {
    await withPair(async () => {
      const { state, sockets } = fakeState()
      const inbox = new TestInbox(state)
      await connect(inbox, 'a')
      expect(JSON.parse(sockets[0]!.sent[0]!)).toEqual({ type: 'ready', seq: 0 })
      await notify(inbox, [{ type: 'message', id: 1 }, { type: 'receipt' }, 'basura', { sinTipo: true }])
      await notify(inbox, [{ type: 'typing' }], true)
      expect(sockets[0]!.sent.slice(1).map((frame) => JSON.parse(frame))).toEqual([{ type: 'message', id: 1, seq: 1 }, { type: 'receipt', seq: 2 }, { type: 'typing' }])
      await connect(inbox, 'a')
      expect(JSON.parse(sockets[1]!.sent[0]!)).toEqual({ type: 'ready', seq: 2 })
    })
  })

  it('al borrar la cuenta cierra sus conexiones y no deja nada apuntado, tampoco cuando el cierre llega después', async () => {
    await withPair(async () => {
      const { state, sockets, store } = fakeState()
      const inbox = new TestInbox(state)
      await connect(inbox, 'a')
      await notify(inbox, [{ type: 'message' }])
      expect(store.size).toBeGreaterThan(0)
      await inbox.fetch(new Request('https://inbox.internal/forget', { method: 'POST' }))
      expect(sockets[0]!.closed).toBe(true)
      await inbox.webSocketClose(sockets[0]!)
      expect(store.size).toBe(0)
    })
  })

  it('sin una petición WebSocket responde 426', async () => {
    const { state } = fakeState()
    expect((await new Inbox(state).fetch(new Request('https://inbox.internal/connect'))).status).toBe(426)
    expect(PING).toBe('{"type":"ping"}')
  })

  it('avisa a quien mira el chat cuando la cuenta entra y sale, y un socket viejo no cuenta como conectado', async () => {
    await withPair(async () => {
      const told: Array<{ to: string; body: any }> = []
      const namespace = {
        idFromName: (name: string) => name,
        get: (id: unknown) => ({ fetch: async (_url: Request | string, init?: RequestInit) => (told.push({ to: String(id), body: JSON.parse(String(init?.body)) }), Response.json({})) }),
      }
      const { state, sockets } = fakeState()
      const inbox = new TestInbox(state, { INBOX: namespace })
      const watch = () => inbox.fetch(new Request('https://inbox.internal/watch', { method: 'POST', body: JSON.stringify({ watcher: '11111111-1111-4111-8111-111111111111' }) }))
      expect(await (await watch()).json()).toEqual({ online: false, lastSeenAt: null })
      await connect(inbox, 'owner-id')
      expect(told.at(-1)).toMatchObject({ to: '11111111-1111-4111-8111-111111111111', body: { transient: true, events: [{ type: 'presence', userId: 'owner-id', online: true }] } })
      expect(await (await watch()).json()).toEqual({ online: true, lastSeenAt: null })
      // Not heard for longer than the limit: a leftover socket.
      sockets[0]!.note = { openedAt: Date.now() - STALE_SOCKET_MS - 1 }
      expect(((await (await watch()).json()) as { online: boolean }).online).toBe(false)
      sockets[0]!.note = { openedAt: Date.now() }
      await inbox.webSocketClose(sockets[0]!)
      expect(told.at(-1)!.body.events[0]).toMatchObject({ type: 'presence', online: false })
      const after = (await (await watch()).json()) as { online: boolean; lastSeenAt: string | null }
      expect(after.online).toBe(false)
      expect(after.lastSeenAt).not.toBeNull()
    })
  })
})
