import { createApp, type Deps } from '../src/app.ts'
import { generateKeyPair, type KeyPair } from '../src/e2e.ts'
import type { AppEnv } from '../src/env.ts'
import { MemoryLive } from '../src/live.ts'
import { MemoryStorage } from '../src/storage.ts'
import { LocalDb } from './db.ts'

export type Person = { id: string; username: string; token: string; pin: string; keys: KeyPair; user: Record<string, unknown>; deviceId: string }

/** The whole server in memory: real SQL, fake bucket, events kept in a list. */
export class World {
  readonly db: LocalDb
  readonly storage = new MemoryStorage()
  readonly live = new MemoryLive()
  readonly deferred: Promise<unknown>[] = []
  readonly env: AppEnv
  readonly deps: Deps
  private readonly app: ReturnType<typeof createApp>

  private constructor(db: LocalDb, env: AppEnv, fetcher?: typeof fetch) {
    this.db = db
    this.env = env
    const deps: Deps = (this.deps = { db, storage: this.storage, live: this.live, env, defer: (work) => void this.deferred.push(work), fetcher })
    this.app = createApp(() => deps)
  }

  static async create(env: AppEnv = {}, fetcher?: typeof fetch): Promise<World> {
    return new World(await LocalDb.create(), { DEV_LOGIN: '1', ...env }, fetcher)
  }

  /** Waits for what the routes left running after answering. */
  async settle() {
    while (this.deferred.length > 0) await Promise.allSettled(this.deferred.splice(0))
  }

  async request(method: string, path: string, options: { token?: string; body?: unknown; bytes?: Uint8Array; type?: string; ip?: string } = {}) {
    const headers: Record<string, string> = {}
    if (options.token) headers.authorization = `Bearer ${options.token}`
    if (options.ip) headers['cf-connecting-ip'] = options.ip
    let body: BodyInitLike | undefined
    if (options.bytes) {
      headers['content-type'] = options.type ?? 'application/octet-stream'
      body = options.bytes
    } else if (options.body !== undefined) {
      headers['content-type'] = 'application/json'
      body = JSON.stringify(options.body)
    }
    const response = await this.app.request(path, { method, headers, body: body as never })
    await this.settle()
    return response
  }

  /** Calls the API and answers the JSON, failing loudly on anything but 200. */
  async api<T = Record<string, any>>(method: string, path: string, options: { token?: string; body?: unknown; bytes?: Uint8Array; type?: string; ip?: string } = {}): Promise<T> {
    const response = await this.request(method, path, options)
    const text = await response.text()
    if (response.status !== 200) throw new Error(`${method} ${path} → ${response.status} ${text}`)
    return JSON.parse(text) as T
  }

  /** Status and code of a call expected to be refused. */
  async refused(method: string, path: string, options: { token?: string; body?: unknown; bytes?: Uint8Array; type?: string; ip?: string } = {}): Promise<{ status: number; code: string | null }> {
    const response = await this.request(method, path, options)
    const body = (await response.json().catch(() => null)) as { code?: string | null } | null
    return { status: response.status, code: body?.code ?? null }
  }

  /** Someone signed in and with their profile made. */
  async person(username: string, birthDate = '1995-05-20', email?: string): Promise<Person> {
    const session = await this.api('POST', '/v1/auth/dev', { body: { subject: username, device: 'iPhone de pruebas', email } })
    const keys = await generateKeyPair()
    const done = await this.api('POST', '/v1/me/onboard', {
      token: session.token,
      body: { username, birthDate, displayName: username[0]!.toUpperCase() + username.slice(1), publicKey: keys.publicKey, acceptTerms: true },
    })
    const deviceId = crypto.randomUUID()
    await this.api('PUT', '/v1/device', { token: session.token, body: { id: deviceId, name: 'iPhone de pruebas' } })
    return { id: done.user.id, username, token: session.token, pin: done.user.pin, keys, user: done.user, deviceId }
  }

  /** The same account signed in on another device (or again on the same one, given its id). */
  async anotherDevice(person: Person, deviceId: string = crypto.randomUUID()): Promise<Person> {
    const session = await this.api('POST', '/v1/auth/dev', { body: { subject: person.username, device: 'iPad de pruebas' } })
    await this.api('PUT', '/v1/device', { token: session.token, body: { id: deviceId, name: 'iPad de pruebas' } })
    return { ...person, token: session.token, deviceId }
  }

  /** What a device has pending, as the app asks for it. */
  async pending(person: Person): Promise<Array<Record<string, any>>> {
    return (await this.api('GET', '/v1/queue', { token: person.token })).items
  }

  /** The device confirms it stored those items. */
  async ack(person: Person, items: Array<Record<string, any>>) {
    return this.api('POST', '/v1/queue/ack', { token: person.token, body: { ids: items.map((item) => item.id) } })
  }

  async befriend(a: Person, b: Person) {
    await this.api('POST', '/v1/friends/requests', { token: a.token, body: { username: b.username } })
    await this.api('POST', `/v1/friends/${a.id}/respond`, { token: b.token, body: { accept: true } })
  }

  close() {
    return this.db.close()
  }
}

type BodyInitLike = string | Uint8Array
