import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { World } from './harness.ts'

const RP = 'connectify.test'
let world: World
beforeAll(async () => {
  world = await World.create({ PASSKEY_RP_ID: RP, APPLE_TEAM_ID: 'TEAM123456', APPLE_BUNDLE_ID: 'com.example.app' })
})
afterAll(() => world.close())

const b64url = (bytes: Uint8Array | ArrayBuffer) => Buffer.from(bytes as Uint8Array).toString('base64url')
const sha256 = async (bytes: Uint8Array) => new Uint8Array(await crypto.subtle.digest('SHA-256', Uint8Array.from(bytes)))
const concat = (...parts: Uint8Array[]) => Uint8Array.from(parts.flatMap((part) => [...part]))

// The little CBOR an authenticator writes.
const head = (major: number, value: number) => (value < 24 ? [major << 5 | value] : value < 256 ? [major << 5 | 24, value] : [major << 5 | 25, value >> 8, value & 255])
const bytes = (value: Uint8Array) => Uint8Array.from([...head(2, value.length), ...value])
const text = (value: string) => Uint8Array.from([...head(3, value.length), ...new TextEncoder().encode(value)])
const int = (value: number) => Uint8Array.from(value >= 0 ? head(0, value) : head(1, -1 - value))

/** ECDSA signatures come out of Web Crypto as r|s; an authenticator sends them in DER. */
function toDer(raw: Uint8Array): Uint8Array {
  const part = (number: Uint8Array) => {
    let trimmed = number
    while (trimmed.length > 1 && trimmed[0] === 0) trimmed = trimmed.subarray(1)
    if (trimmed[0]! & 0x80) trimmed = concat(Uint8Array.of(0), trimmed)
    return concat(Uint8Array.of(2, trimmed.length), trimmed)
  }
  const body = concat(part(raw.subarray(0, 32)), part(raw.subarray(32)))
  return concat(Uint8Array.of(0x30, body.length), body)
}

/** A passkey as an iPhone holds it, without the iPhone. */
class Authenticator {
  readonly keys: { publicKey: CryptoKey; privateKey: CryptoKey }
  readonly id: Uint8Array
  readonly rpId: string
  counter = 0

  private constructor(keys: { publicKey: CryptoKey; privateKey: CryptoKey }, id: Uint8Array, rpId: string) {
    this.keys = keys
    this.id = id
    this.rpId = rpId
  }

  static async create(rpId = RP) {
    const keys = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify'])
    return new Authenticator(keys, crypto.getRandomValues(new Uint8Array(20)), rpId)
  }

  private clientData(type: string, challenge: string, origin = `https://${this.rpId}`) {
    return new TextEncoder().encode(JSON.stringify({ type, challenge, origin }))
  }

  private async authData(flags: number, extra: Uint8Array = new Uint8Array()) {
    const count = Uint8Array.of(0, 0, this.counter >> 8, this.counter & 255)
    return concat(await sha256(new TextEncoder().encode(this.rpId)), Uint8Array.of(flags), count, extra)
  }

  async register(challenge: string, change: { origin?: string; flags?: number } = {}) {
    const point = new Uint8Array(await crypto.subtle.exportKey('raw', this.keys.publicKey))
    const cose = concat(Uint8Array.of(0xa5), int(1), int(2), int(3), int(-7), int(-1), int(1), int(-2), bytes(point.subarray(1, 33)), int(-3), bytes(point.subarray(33)))
    const attested = concat(new Uint8Array(16), Uint8Array.of(0, this.id.length), this.id, cose)
    const authData = await this.authData(change.flags ?? 0x45, attested)
    const attestation = concat(Uint8Array.of(0xa3), text('fmt'), text('none'), text('attStmt'), Uint8Array.of(0xa0), text('authData'), bytes(authData))
    return { challenge, clientDataJSON: b64url(this.clientData('webauthn.create', challenge, change.origin)), attestationObject: b64url(attestation) }
  }

  async assert(challenge: string, change: { origin?: string; flags?: number; type?: string } = {}) {
    const clientData = this.clientData(change.type ?? 'webauthn.get', challenge, change.origin)
    const authData = await this.authData(change.flags ?? 0x05)
    const signature = new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, this.keys.privateKey, Uint8Array.from(concat(authData, await sha256(clientData)))))
    return { challenge, credentialId: b64url(this.id), clientDataJSON: b64url(clientData), authenticatorData: b64url(authData), signature: b64url(toDer(signature)) }
  }
}

const challenge = async (kind: 'register' | 'login') => (await world.api('POST', '/v1/auth/passkey/challenge', { body: { kind } })).challenge as string

describe('passkeys', () => {
  it('crea una cuenta con passkey y vuelve a entrar con ella', async () => {
    const phone = await Authenticator.create()
    const start = await world.api('POST', '/v1/auth/passkey/challenge', { body: { kind: 'register' } })
    expect(start.rpId).toBe(RP)
    const opened = await world.api('POST', '/v1/auth/passkey/register', { body: { ...(await phone.register(start.challenge)), device: 'iPhone de prueba' } })
    expect(opened.isNew).toBe(true)
    expect(opened.user.providers).toEqual(['passkey'])
    expect((await world.api('GET', '/v1/me', { token: opened.token })).user.id).toBe(opened.user.id)

    const keys = (await world.person('pk_keys')).keys
    await world.api('POST', '/v1/me/onboard', { token: opened.token, body: { username: 'pk_nueva', birthDate: '1995-05-20', displayName: 'Nueva', publicKey: keys.publicKey, acceptTerms: true } })
    const again = await world.api('POST', '/v1/auth/passkey/login', { body: await phone.assert(await challenge('login')) })
    expect(again.isNew).toBe(false)
    expect(again.user.id).toBe(opened.user.id)
    expect(again.token).not.toBe(opened.token)
    const { passkeys } = await world.api('GET', '/v1/me/passkeys', { token: again.token })
    expect(passkeys).toHaveLength(1)
    expect(passkeys[0].deviceName).toBe('iPhone de prueba')
    expect(passkeys[0].lastUsedAt).not.toBeNull()
  })

  it('un reto vale una sola vez, y solo para lo que se pidió', async () => {
    const phone = await Authenticator.create()
    const first = await challenge('register')
    await world.api('POST', '/v1/auth/passkey/register', { body: await phone.register(first) })
    const other = await Authenticator.create()
    await expect(world.api('POST', '/v1/auth/passkey/register', { body: await other.register(first) })).rejects.toThrow(/challenge_expired/)
    const login = await challenge('login')
    await world.api('POST', '/v1/auth/passkey/login', { body: await phone.assert(login) })
    await expect(world.api('POST', '/v1/auth/passkey/login', { body: await phone.assert(login) })).rejects.toThrow(/challenge_expired/)
    // A challenge to sign in does not register, nor the other way round.
    await expect(world.api('POST', '/v1/auth/passkey/register', { body: await other.register(await challenge('login')) })).rejects.toThrow(/challenge_expired/)
    await expect(world.api('POST', '/v1/auth/passkey/login', { body: await phone.assert(await challenge('register')) })).rejects.toThrow(/challenge_expired/)
    // One made up by the phone is no good either.
    await expect(world.api('POST', '/v1/auth/passkey/login', { body: await phone.assert(Buffer.alloc(32, 1).toString('base64url')) })).rejects.toThrow(/challenge_expired/)
  })

  it('rechaza otra web, otra clave, una firma tocada y a quien no se verificó', async () => {
    const phone = await Authenticator.create()
    await world.api('POST', '/v1/auth/passkey/register', { body: await phone.register(await challenge('register')) })
    const refused = async (body: Record<string, unknown>, code = /passkey_invalid/) =>
      expect(world.api('POST', '/v1/auth/passkey/login', { body })).rejects.toThrow(code)

    await refused(await phone.assert(await challenge('login'), { origin: 'https://evil.example' }))
    await refused(await phone.assert(await challenge('login'), { type: 'webauthn.create' }))
    // Present but not verified with Face ID or the code.
    await refused(await phone.assert(await challenge('login'), { flags: 0x01 }))
    // Signed for another site: the hash of the domain does not match.
    const elsewhere = await Authenticator.create('otra.example')
    await world.api('POST', '/v1/auth/passkey/register', { body: await phone.register(await challenge('register')) }).catch(() => undefined)
    await expect(world.api('POST', '/v1/auth/passkey/register', { body: await elsewhere.register(await challenge('register'), { origin: `https://${RP}` }) })).rejects.toThrow(/passkey_invalid/)
    // Someone else's key under this passkey's id.
    const thief = await Authenticator.create()
    const forged = await thief.assert(await challenge('login'))
    await refused({ ...forged, credentialId: b64url(phone.id) })
    // A signature with one byte changed.
    const good = await phone.assert(await challenge('login'))
    const broken = Buffer.from(good.signature, 'base64url')
    broken[broken.length - 1] = broken[broken.length - 1]! ^ 1
    await refused({ ...good, signature: broken.toString('base64url') })
    // A passkey nobody registered.
    await refused(await thief.assert(await challenge('login')), /passkey_unknown/)
    // Registering needs the verification too, and the right origin.
    const fresh = await Authenticator.create()
    await expect(world.api('POST', '/v1/auth/passkey/register', { body: await fresh.register(await challenge('register'), { flags: 0x41 }) })).rejects.toThrow(/passkey_invalid/)
    await expect(world.api('POST', '/v1/auth/passkey/register', { body: await fresh.register(await challenge('register'), { origin: 'https://evil.example' }) })).rejects.toThrow(/passkey_invalid/)
    await expect(world.api('POST', '/v1/auth/passkey/register', { body: { challenge: await challenge('register'), clientDataJSON: 'AAAA', attestationObject: 'AAAA' } })).rejects.toThrow(/passkey_invalid/)
  })

  it('un contador que retrocede delata una copia', async () => {
    const phone = await Authenticator.create()
    phone.counter = 5
    await world.api('POST', '/v1/auth/passkey/register', { body: await phone.register(await challenge('register')) })
    phone.counter = 6
    await world.api('POST', '/v1/auth/passkey/login', { body: await phone.assert(await challenge('login')) })
    await expect(world.api('POST', '/v1/auth/passkey/login', { body: await phone.assert(await challenge('login')) })).rejects.toThrow(/passkey_invalid/)
  })

  it('quien entró con otra cuenta añade una passkey, entra con ella y no puede quedarse sin forma de entrar', async () => {
    const ana = await world.person('pk_ana')
    expect((await world.api('GET', '/v1/me', { token: ana.token })).user.providers).toEqual(['google'])
    const phone = await Authenticator.create()
    const start = await world.api('POST', '/v1/me/passkeys/challenge', { token: ana.token })
    expect(start.username).toBe('pk_ana')
    expect(start.exclude).toEqual([])
    // The challenge of one account does not work for a new account, nor for another person.
    const beto = await world.person('pk_beto')
    await expect(world.api('POST', '/v1/me/passkeys', { token: beto.token, body: await phone.register(start.challenge) })).rejects.toThrow(/challenge_expired/)
    const mine = await world.api('POST', '/v1/me/passkeys/challenge', { token: ana.token })
    await expect(world.api('POST', '/v1/auth/passkey/register', { body: await phone.register(mine.challenge) })).rejects.toThrow(/challenge_expired/)

    const added = await world.api('POST', '/v1/me/passkeys', { token: ana.token, body: await phone.register((await world.api('POST', '/v1/me/passkeys/challenge', { token: ana.token })).challenge) })
    expect(added.user.providers).toEqual(['google', 'passkey'])
    const next = await world.api('POST', '/v1/me/passkeys/challenge', { token: ana.token })
    expect(next.exclude).toEqual([b64url(phone.id)])

    const entered = await world.api('POST', '/v1/auth/passkey/login', { body: await phone.assert(await challenge('login')) })
    expect(entered.user.id).toBe(ana.id)
    expect(entered.user.username).toBe('pk_ana')

    // The same passkey cannot be registered twice.
    await expect(world.api('POST', '/v1/me/passkeys', { token: beto.token, body: await phone.register((await world.api('POST', '/v1/me/passkeys/challenge', { token: beto.token })).challenge) })).rejects.toThrow(/passkey_invalid/)

    const removed = await world.api('DELETE', `/v1/me/passkeys/${b64url(phone.id)}`, { token: ana.token })
    expect(removed.user.providers).toEqual(['google'])
    await expect(world.api('POST', '/v1/auth/passkey/login', { body: await phone.assert(await challenge('login')) })).rejects.toThrow(/passkey_unknown/)

    // An account that only has its passkey keeps it.
    const solo = await Authenticator.create()
    const opened = await world.api('POST', '/v1/auth/passkey/register', { body: await solo.register(await challenge('register')) })
    await world.api('POST', '/v1/me/onboard', { token: opened.token, body: { username: 'pk_solo', birthDate: '1995-05-20', displayName: 'Solo', publicKey: ana.keys.publicKey, acceptTerms: true } })
    await expect(world.api('DELETE', `/v1/me/passkeys/${b64url(solo.id)}`, { token: opened.token })).rejects.toThrow(/last_sign_in/)
  })

  it('sirve el archivo que asocia el dominio con la app, y dice a la app qué dominio usar', async () => {
    const file = await world.request('GET', '/.well-known/apple-app-site-association')
    expect(file.status).toBe(200)
    expect(await file.json()).toEqual({ webcredentials: { apps: ['TEAM123456.com.example.app'] } })
    expect((await world.api('GET', '/v1/config')).passkeyDomain).toBe(RP)
    const plain = await World.create()
    await expect(plain.api('POST', '/v1/auth/passkey/challenge', { body: { kind: 'login' } })).rejects.toThrow(/not_configured/)
    expect((await plain.request('GET', '/.well-known/apple-app-site-association')).status).toBe(404)
    await plain.close()
  })
})
