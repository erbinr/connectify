/**
 * Sign in with Apple and with Google.
 *
 * The app gets an identity token from Apple or Google on the phone and sends it
 * here. This checks the signature against their public keys, who it was issued
 * for and that it has not expired. What identifies the account is `sub`.
 */

import { HttpError } from './errors.ts'

export type Identity = { provider: 'apple' | 'google'; subject: string; email: string | null }

type Jwk = { kid: string; kty: string; alg?: string; n: string; e: string }
type Claims = { iss?: string; aud?: string | string[]; sub?: string; exp?: number; email?: string; email_verified?: boolean | string; nonce?: string }

const APPLE_KEYS = 'https://appleid.apple.com/auth/keys'
const APPLE_ISSUER = 'https://appleid.apple.com'
const GOOGLE_KEYS = 'https://www.googleapis.com/oauth2/v3/certs'
const GOOGLE_ISSUERS = ['https://accounts.google.com', 'accounts.google.com']
const KEYS_TTL_MS = 60 * 60 * 1000
/** Clocks differ a little between servers. */
const SKEW_SECONDS = 60

const cache = new Map<string, { at: number; keys: Jwk[] }>()

export function resetKeyCacheForTests() {
  cache.clear()
}

async function loadKeys(url: string, fetcher: typeof fetch, fresh: boolean): Promise<Jwk[]> {
  const hit = cache.get(url)
  if (hit && !fresh && Date.now() - hit.at < KEYS_TTL_MS) return hit.keys
  let response: Response
  try {
    response = await fetcher(url, { signal: AbortSignal.timeout(8000) })
  } catch (error) {
    throw new HttpError(503, 'No hemos podido comprobar tu inicio de sesión. Inténtalo otra vez.', { point: 'oauth.keys', upstream: new URL(url).host, cause: error })
  }
  if (!response.ok) {
    throw new HttpError(503, 'No hemos podido comprobar tu inicio de sesión. Inténtalo otra vez.', { point: 'oauth.keys', upstream: new URL(url).host, context: { status: response.status } })
  }
  const body = (await response.json()) as { keys?: Jwk[] }
  const keys = Array.isArray(body.keys) ? body.keys : []
  cache.set(url, { at: Date.now(), keys })
  return keys
}

function decodePart<T>(part: string): T | null {
  try {
    return JSON.parse(Buffer.from(part, 'base64url').toString('utf8')) as T
  } catch {
    return null
  }
}

const REJECTED = 'No hemos podido verificar tu inicio de sesión.'

/** Verifies an RS256 JWT against a JWKS and answers its claims. Throws 401 on anything off. */
async function verify(token: unknown, keysUrl: string, fetcher: typeof fetch, point: string): Promise<Claims> {
  if (typeof token !== 'string' || token.length > 8192) throw new HttpError(401, REJECTED, { point, code: 'bad_token' })
  const parts = token.split('.')
  if (parts.length !== 3) throw new HttpError(401, REJECTED, { point, code: 'bad_token' })
  const header = decodePart<{ alg?: string; kid?: string }>(parts[0]!)
  const claims = decodePart<Claims>(parts[1]!)
  if (!header || !claims || header.alg !== 'RS256' || !header.kid) throw new HttpError(401, REJECTED, { point, code: 'bad_token' })
  let jwk = (await loadKeys(keysUrl, fetcher, false)).find((key) => key.kid === header.kid)
  // They rotate keys: one we have not seen yet is worth one fresh look.
  if (!jwk) jwk = (await loadKeys(keysUrl, fetcher, true)).find((key) => key.kid === header.kid)
  if (!jwk) throw new HttpError(401, REJECTED, { point, code: 'unknown_key' })
  const key = await crypto.subtle.importKey('jwk', { kty: jwk.kty, n: jwk.n, e: jwk.e, alg: 'RS256', ext: true }, { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['verify'])
  const valid = await crypto.subtle.verify('RSASSA-PKCS1-v1_5', key, Buffer.from(parts[2]!, 'base64url'), new TextEncoder().encode(`${parts[0]}.${parts[1]}`))
  if (!valid) throw new HttpError(401, REJECTED, { point, code: 'bad_signature' })
  if (typeof claims.exp !== 'number' || claims.exp + SKEW_SECONDS < Date.now() / 1000) throw new HttpError(401, 'Tu inicio de sesión ha caducado. Inténtalo otra vez.', { point, code: 'expired' })
  if (typeof claims.sub !== 'string' || claims.sub.length === 0 || claims.sub.length > 255) throw new HttpError(401, REJECTED, { point, code: 'bad_token' })
  return claims
}

function audiences(claims: Claims): string[] {
  return Array.isArray(claims.aud) ? claims.aud : typeof claims.aud === 'string' ? [claims.aud] : []
}

function verifiedEmail(claims: Claims): string | null {
  const verified = claims.email_verified === true || claims.email_verified === 'true'
  return verified && typeof claims.email === 'string' && claims.email.length <= 254 ? claims.email.toLowerCase() : null
}

async function sha256Hex(text: string): Promise<string> {
  return Buffer.from(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text))).toString('hex')
}

/** rawNonce: what the app generated; Apple puts its SHA-256 in the token, so a stolen token cannot be replayed. */
export async function verifyApple(token: unknown, bundleId: string, rawNonce: string | null, fetcher: typeof fetch = fetch): Promise<Identity> {
  const point = 'oauth.apple'
  const claims = await verify(token, APPLE_KEYS, fetcher, point)
  if (claims.iss !== APPLE_ISSUER || !audiences(claims).includes(bundleId)) throw new HttpError(401, REJECTED, { point, code: 'wrong_audience' })
  // A token made for a nonce is no good without it: leaving it out must not skip the check.
  if ((rawNonce !== null || claims.nonce !== undefined) && claims.nonce !== (await sha256Hex(rawNonce ?? ''))) throw new HttpError(401, REJECTED, { point, code: 'wrong_nonce' })
  return { provider: 'apple', subject: claims.sub!, email: verifiedEmail(claims) }
}

export async function verifyGoogle(token: unknown, clientIds: string[], fetcher: typeof fetch = fetch): Promise<Identity> {
  const point = 'oauth.google'
  const claims = await verify(token, GOOGLE_KEYS, fetcher, point)
  if (!GOOGLE_ISSUERS.includes(claims.iss ?? '') || !audiences(claims).some((aud) => clientIds.includes(aud))) {
    throw new HttpError(401, REJECTED, { point, code: 'wrong_audience' })
  }
  return { provider: 'google', subject: claims.sub!, email: verifiedEmail(claims) }
}

// ---------------------------------------------------------------------------
// Apple's grant: kept only so that deleting the account can revoke it.
// ---------------------------------------------------------------------------

export type AppleKeys = { teamId: string; keyId: string; privateKey: string; clientId: string }

async function importP8(pem: string): Promise<CryptoKey> {
  try {
    const base64 = pem.replace(/-----[^-]+-----/g, '').replace(/\\n/g, '').replace(/\s+/g, '')
    return await crypto.subtle.importKey('pkcs8', Buffer.from(base64, 'base64'), { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign'])
  } catch {
    // Without the original error: it must never carry a piece of the key.
    throw new Error('La clave .p8 no es válida.')
  }
}

/** The "client secret" Apple asks for: a short-lived JWT signed with the .p8 key. */
export async function appleClientSecret(keys: AppleKeys, now = Date.now()): Promise<string> {
  const iat = Math.floor(now / 1000)
  const head = Buffer.from(JSON.stringify({ alg: 'ES256', kid: keys.keyId })).toString('base64url')
  const body = Buffer.from(JSON.stringify({ iss: keys.teamId, iat, exp: iat + 300, aud: APPLE_ISSUER, sub: keys.clientId })).toString('base64url')
  const signature = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, await importP8(keys.privateKey), new TextEncoder().encode(`${head}.${body}`))
  return `${head}.${body}.${Buffer.from(signature).toString('base64url')}`
}

/** Trades the one-time code from the sign-in sheet for a refresh token. Null if Apple refuses: signing in still works. */
export async function appleRefreshToken(code: string, keys: AppleKeys, fetcher: typeof fetch = fetch): Promise<string | null> {
  const response = await fetcher(`${APPLE_ISSUER}/auth/token`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ client_id: keys.clientId, client_secret: await appleClientSecret(keys), code, grant_type: 'authorization_code' }),
    signal: AbortSignal.timeout(8000),
  })
  if (!response.ok) {
    await response.body?.cancel()
    return null
  }
  const body = (await response.json()) as { refresh_token?: unknown }
  return typeof body.refresh_token === 'string' ? body.refresh_token : null
}

export async function appleRevoke(refreshToken: string, keys: AppleKeys, fetcher: typeof fetch = fetch): Promise<boolean> {
  const response = await fetcher(`${APPLE_ISSUER}/auth/revoke`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ client_id: keys.clientId, client_secret: await appleClientSecret(keys), token: refreshToken, token_type_hint: 'refresh_token' }),
    signal: AbortSignal.timeout(8000),
  })
  await response.body?.cancel()
  return response.ok
}

// ---------------------------------------------------------------------------
// Sealing: what is stored of Apple's refresh token cannot be used without the Worker's key.
// ---------------------------------------------------------------------------

async function sealKey(base64: string): Promise<CryptoKey> {
  const raw = Buffer.from(base64, 'base64')
  if (raw.length !== 32) throw new Error('TOKEN_SEAL_KEY debe ser 32 bytes en base64.')
  return crypto.subtle.importKey('raw', raw, 'AES-GCM', false, ['encrypt', 'decrypt'])
}

export async function seal(text: string, keyBase64: string): Promise<string> {
  const iv = crypto.getRandomValues(new Uint8Array(12))
  const sealed = await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, await sealKey(keyBase64), new TextEncoder().encode(text))
  return Buffer.concat([iv, new Uint8Array(sealed)]).toString('base64')
}

export async function unseal(sealed: string, keyBase64: string): Promise<string | null> {
  try {
    const raw = Buffer.from(sealed, 'base64')
    const opened = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: raw.subarray(0, 12) }, await sealKey(keyBase64), raw.subarray(12))
    return new TextDecoder().decode(opened)
  } catch {
    return null
  }
}
