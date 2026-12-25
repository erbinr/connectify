import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { resetKeyCacheForTests, seal, unseal } from '../src/oauth.ts'
import { World } from './harness.ts'

/** A stand-in for Apple and Google: its own signing key, served where theirs would be. */
async function issuer() {
  const pair = (await crypto.subtle.generateKey({ name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['sign', 'verify'])) as unknown as {
    publicKey: CryptoKey
    privateKey: CryptoKey
  }
  const jwk = await crypto.subtle.exportKey('jwk', pair.publicKey)
  const sign = async (claims: Record<string, unknown>, kid = 'k1', key = pair.privateKey) => {
    const head = Buffer.from(JSON.stringify({ alg: 'RS256', kid })).toString('base64url')
    const body = Buffer.from(JSON.stringify(claims)).toString('base64url')
    const signature = await crypto.subtle.sign('RSASSA-PKCS1-v1_5', key, new TextEncoder().encode(`${head}.${body}`))
    return `${head}.${body}.${Buffer.from(signature).toString('base64url')}`
  }
  return { jwks: { keys: [{ ...jwk, kid: 'k1', alg: 'RS256' }] }, sign }
}

const soon = () => Math.floor(Date.now() / 1000) + 600
const BUNDLE = 'com.example.connectify'
const GOOGLE_ID = '1234-abc.apps.googleusercontent.com'

let world: World
let apple: Awaited<ReturnType<typeof issuer>>
let google: Awaited<ReturnType<typeof issuer>>
const calls: Array<{ url: string; body: string }> = []

beforeAll(async () => {
  apple = await issuer()
  google = await issuer()
  resetKeyCacheForTests()
  const fetcher = (async (input: Request | string | URL, init?: RequestInit) => {
    const url = String(input)
    calls.push({ url, body: String(init?.body ?? '') })
    if (url === 'https://appleid.apple.com/auth/keys') return Response.json(apple.jwks)
    if (url === 'https://www.googleapis.com/oauth2/v3/certs') return Response.json(google.jwks)
    if (url === 'https://appleid.apple.com/auth/token') return Response.json({ refresh_token: 'apple-refresh-123' })
    if (url === 'https://appleid.apple.com/auth/revoke') return new Response(null, { status: 200 })
    return new Response('no', { status: 404 })
  }) as typeof fetch
  const p8 = (await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign'])) as unknown as { privateKey: CryptoKey }
  const pkcs8 = Buffer.from(await crypto.subtle.exportKey('pkcs8', p8.privateKey)).toString('base64')
  world = await World.create(
    {
      APPLE_BUNDLE_ID: BUNDLE,
      APPLE_TEAM_ID: 'TEAM123456',
      APPLE_SIGNIN_KEY: `-----BEGIN PRIVATE KEY-----\n${pkcs8}\n-----END PRIVATE KEY-----`,
      APPLE_SIGNIN_KEY_ID: 'KEY1234567',
      GOOGLE_CLIENT_IDS: `${GOOGLE_ID}, otro.apps.googleusercontent.com`,
      TOKEN_SEAL_KEY: Buffer.alloc(32, 9).toString('base64'),
    },
    fetcher,
  )
})
afterAll(() => world.close())

describe('inicio de sesión con Apple', () => {
  it('un token firmado por Apple para esta app abre sesión, y el mismo sub es la misma cuenta', async () => {
    const identityToken = await apple.sign({ iss: 'https://appleid.apple.com', aud: BUNDLE, sub: 'apple-user-1', exp: soon(), email: 'x@privaterelay.appleid.com', email_verified: 'true' })
    const first = await world.api('POST', '/v1/auth/apple', { body: { identityToken, device: 'iPhone 17' } })
    expect(first.isNew).toBe(true)
    expect(first.token.length).toBeGreaterThan(40)
    expect(first.user.providers).toEqual(['apple'])
    const again = await world.api('POST', '/v1/auth/apple', { body: { identityToken } })
    expect(again.isNew).toBe(false)
    expect(again.user.id).toBe(first.user.id)
    expect((await world.api('GET', '/v1/me', { token: again.token })).user.id).toBe(first.user.id)
    // The bearer token is stored only as its hash.
    const sessions = await world.db.pg.query<{ token_hash: string }>('select token_hash from public.sessions where user_id = $1', [first.user.id])
    expect(sessions.rows.map((row) => row.token_hash)).not.toContain(first.token)
    expect(sessions.rows.every((row) => /^[0-9a-f]{64}$/.test(row.token_hash))).toBe(true)
  })

  it('rechaza otro destinatario, otro emisor, un token caducado, otra firma y un nonce que no cuadra', async () => {
    const base = { iss: 'https://appleid.apple.com', aud: BUNDLE, sub: 'apple-user-2', exp: soon() }
    const refuse = async (identityToken: string, nonce?: string) => (await world.refused('POST', '/v1/auth/apple', { body: { identityToken, nonce } })).code
    expect(await refuse(await apple.sign({ ...base, aud: 'com.otra.app' }))).toBe('wrong_audience')
    expect(await refuse(await apple.sign({ ...base, iss: 'https://evil.example' }))).toBe('wrong_audience')
    expect(await refuse(await apple.sign({ ...base, exp: Math.floor(Date.now() / 1000) - 3600 }))).toBe('expired')
    expect(await refuse(await google.sign(base))).toBe('bad_signature')
    expect(await refuse(await apple.sign(base, 'k9'))).toBe('unknown_key')
    expect(await refuse('no.es.unjwt')).toBe('bad_token')
    const unsigned = `${Buffer.from(JSON.stringify({ alg: 'none', kid: 'k1' })).toString('base64url')}.${Buffer.from(JSON.stringify(base)).toString('base64url')}.`
    expect(await refuse(unsigned)).toBe('bad_token')
    const nonceHash = Buffer.from(await crypto.subtle.digest('SHA-256', new TextEncoder().encode('nonce-bueno'))).toString('hex')
    const withNonce = await apple.sign({ ...base, nonce: nonceHash })
    expect(await refuse(withNonce, 'otro-nonce')).toBe('wrong_nonce')
    // Leaving the nonce out does not skip the check.
    expect(await refuse(withNonce)).toBe('wrong_nonce')
    expect((await world.api('POST', '/v1/auth/apple', { body: { identityToken: withNonce, nonce: 'nonce-bueno' } })).isNew).toBe(true)
  })

  it('guarda sellado el permiso de Apple y lo revoca al borrar la cuenta', async () => {
    const identityToken = await apple.sign({ iss: 'https://appleid.apple.com', aud: BUNDLE, sub: 'apple-user-3', exp: soon() })
    const session = await world.api('POST', '/v1/auth/apple', { body: { identityToken, authorizationCode: 'code-abc' } })
    const exchange = calls.find((call) => call.url.endsWith('/auth/token'))!
    expect(new URLSearchParams(exchange.body).get('code')).toBe('code-abc')
    expect(new URLSearchParams(exchange.body).get('client_id')).toBe(BUNDLE)
    const stored = await world.db.pg.query<{ apple_refresh_token: string }>('select apple_refresh_token from public.identities where user_id = $1', [session.user.id])
    expect(stored.rows[0]!.apple_refresh_token).not.toContain('apple-refresh-123')
    expect(await unseal(stored.rows[0]!.apple_refresh_token, world.env.TOKEN_SEAL_KEY!)).toBe('apple-refresh-123')
    const gone = await world.api('DELETE', '/v1/me', { token: session.token })
    expect(gone).toEqual({ ok: true })
    const revoke = calls.find((call) => call.url.endsWith('/auth/revoke'))!
    expect(new URLSearchParams(revoke.body).get('token')).toBe('apple-refresh-123')
    expect(new URLSearchParams(revoke.body).get('token_type_hint')).toBe('refresh_token')
  })
})

describe('inicio de sesión con Google', () => {
  it('acepta un token de Google para uno de los clientes configurados y nada más', async () => {
    const base = { iss: 'https://accounts.google.com', aud: GOOGLE_ID, sub: 'google-user-1', exp: soon(), email: 'Persona@Example.com', email_verified: true }
    const session = await world.api('POST', '/v1/auth/google', { body: { idToken: await google.sign(base) } })
    expect(session.user.providers).toEqual(['google'])
    const identity = await world.db.pg.query<{ email: string }>('select email from public.identities where user_id = $1', [session.user.id])
    expect(identity.rows[0]!.email).toBe('persona@example.com')
    expect((await world.refused('POST', '/v1/auth/google', { body: { idToken: await google.sign({ ...base, aud: 'ajeno.apps.googleusercontent.com' }) } })).code).toBe('wrong_audience')
    expect((await world.refused('POST', '/v1/auth/google', { body: { idToken: await apple.sign(base) } })).code).toBe('bad_signature')
    // The same person through Apple is a different account: identities are not merged by email.
    const viaApple = await world.api('POST', '/v1/auth/apple', { body: { identityToken: await apple.sign({ iss: 'https://appleid.apple.com', aud: BUNDLE, sub: 'apple-user-9', exp: soon(), email: 'persona@example.com', email_verified: true }) } })
    expect(viaApple.user.id).not.toBe(session.user.id)
  })
})

describe('sellado', () => {
  it('lo sellado no se abre con otra clave ni si se altera', async () => {
    const key = Buffer.alloc(32, 1).toString('base64')
    const sealed = await seal('secreto', key)
    expect(await unseal(sealed, key)).toBe('secreto')
    expect(await unseal(sealed, Buffer.alloc(32, 2).toString('base64'))).toBeNull()
    const raw = Buffer.from(sealed, 'base64')
    raw[raw.length - 1]! ^= 1
    expect(await unseal(raw.toString('base64'), key)).toBeNull()
  })

  it('sin la entrada de pruebas activada, /auth/dev no existe', async () => {
    const closed = await World.create({ DEV_LOGIN: '' })
    expect((await closed.refused('POST', '/v1/auth/dev', { body: { subject: 'x' } })).status).toBe(404)
    await closed.close()
  })
})
