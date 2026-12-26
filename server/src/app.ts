/**
 * The HTTP API of Connectify (/v1) and its public pages.
 *
 * Each route checks the shape of what arrives, calls one database function and
 * then does what the database cannot: move files, push events to open apps and
 * send Apple notices. The rules themselves are in supabase/migrations.
 */

import { Hono, type Context } from 'hono'
import { deliverApns, isDeadDevice, type ApnsKeys, type Notice } from './apns.ts'
import { CodeError, type Db } from './db.ts'
import { MAX_AVATAR_BYTES, MAX_BLOB_BYTES, SESSION_TTL_SECONDS, SUSPENDED_TTL_SECONDS, type AppEnv } from './env.ts'
import { HttpError, ruleError } from './errors.ts'
import { stripJpegMetadata } from './jpeg.ts'
import { byAccount, type Addressed, type Live } from './live.ts'
import { appleRefreshToken, appleRevoke, seal, unseal, verifyApple, verifyGoogle, type AppleKeys, type Identity } from './oauth.ts'
import { credentialId, newChallenge, verifyAssertion, verifyRegistration } from './passkey.ts'
import { identityPrints, networkPrint } from './prints.ts'
import { landingPage, privacyPage, supportPage, termsPage } from './pages.ts'
import type { Storage } from './storage.ts'
import { iceServers } from './turn.ts'

export type Deps = {
  db: Db
  storage: Storage
  live: Live
  env: AppEnv
  /** Work that may finish after the answer is sent (events, notices, file deletes). */
  defer: (work: Promise<unknown>) => void
  fetcher?: typeof fetch
}

type Variables = { deps: Deps; sid: string }
type Ctx = Context<{ Variables: Variables }>
type Result = Record<string, unknown> & { error?: unknown; events?: unknown; push?: unknown; deletePaths?: unknown }

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const BASE64 = /^[A-Za-z0-9+/]+={0,2}$/

function bad(message = 'La solicitud no es válida.', code = 'invalid_request'): never {
  throw new HttpError(400, message, { code })
}

function uuid(value: unknown): string {
  if (typeof value !== 'string' || !UUID.test(value)) bad()
  return (value as string).toLowerCase()
}

function uuids(value: unknown, max: number): string[] {
  if (!Array.isArray(value) || value.length > max) bad()
  return (value as unknown[]).map(uuid)
}

function text(value: unknown, max: number): string {
  if (typeof value !== 'string' || value.length > max) bad()
  return value as string
}

function optionalText(value: unknown, max: number): string | null {
  return value === undefined || value === null ? null : text(value, max)
}

function ciphertext(value: unknown, max: number): string {
  const raw = text(value, max)
  if (raw.length < 24 || !BASE64.test(raw)) bad()
  return raw
}

/** [{userId, wrappedKey}] for a group key. */
function wrappedKeys(value: unknown): Array<{ userId: string; wrappedKey: string }> {
  if (!Array.isArray(value) || value.length === 0 || value.length > 50) bad()
  return (value as unknown[]).map((item) => {
    const entry = item as { userId?: unknown; wrappedKey?: unknown }
    return { userId: uuid(entry?.userId), wrappedKey: ciphertext(entry?.wrappedKey, 400) }
  })
}

async function jsonBody(c: Ctx): Promise<Record<string, unknown>> {
  const body = await c.req.json().catch(() => null)
  if (typeof body !== 'object' || body === null || Array.isArray(body)) bad()
  return body as Record<string, unknown>
}

/** The body as bytes, up to the size of a file. */
async function blob(c: Ctx): Promise<Uint8Array> {
  const declared = Number(c.req.header('content-length'))
  if (Number.isFinite(declared) && declared > MAX_BLOB_BYTES) throw new HttpError(413, 'El archivo es demasiado grande.', { code: 'too_large' })
  const bytes = new Uint8Array(await c.req.arrayBuffer())
  if (bytes.length === 0) bad()
  if (bytes.length > MAX_BLOB_BYTES) throw new HttpError(413, 'El archivo es demasiado grande.', { code: 'too_large' })
  return bytes
}

/** An MP4 container says so right after the size of its first box. */
function isMp4(bytes: Uint8Array): boolean {
  return bytes.length > 12 && Buffer.from(bytes.subarray(4, 8)).toString('latin1') === 'ftyp'
}

async function sha256Hex(value: string): Promise<string> {
  return Buffer.from(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value))).toString('hex')
}

function newToken(): string {
  return Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString('base64url')
}

function appleKeys(env: AppEnv): AppleKeys | null {
  if (!env.APPLE_TEAM_ID || !env.APPLE_SIGNIN_KEY || !env.APPLE_SIGNIN_KEY_ID || !env.APPLE_BUNDLE_ID) return null
  return { teamId: env.APPLE_TEAM_ID, keyId: env.APPLE_SIGNIN_KEY_ID, privateKey: env.APPLE_SIGNIN_KEY, clientId: env.APPLE_BUNDLE_ID }
}

function apnsKeys(env: AppEnv): ApnsKeys | null {
  if (!env.APNS_KEY || !env.APNS_KEY_ID || !env.APPLE_TEAM_ID || !env.APPLE_BUNDLE_ID) return null
  return { privateKey: env.APNS_KEY, keyId: env.APNS_KEY_ID, teamId: env.APPLE_TEAM_ID, topic: env.APPLE_BUNDLE_ID }
}

export function logError(deps: Deps, point: string, error: unknown, userId: string | null = null) {
  const code = error instanceof HttpError ? (error.code ?? String(error.status)) : error instanceof Error ? error.name : 'unknown'
  const context = error instanceof HttpError && error.context ? ` ${JSON.stringify(error.context)}` : ''
  const cause = error instanceof Error && error.cause instanceof Error ? ` (${error.cause.message})` : ''
  const message = `${error instanceof Error ? error.message : String(error)}${cause}${context}`
  deps.defer(deps.db.call('cx_log_error', { p_point: point, p_code: code, p_message: message, p_user: userId }).catch(() => undefined))
}

export function createApp(resolve: (c: Context) => Deps | null) {
  const app = new Hono<{ Variables: Variables }>()

  app.onError((error, c) => {
    const deps = c.get('deps') as Deps | undefined
    if (error instanceof HttpError) {
      if (error.status >= 500 && deps) logError(deps, error.point ?? `${c.req.method} ${c.req.routePath}`, error)
      return c.json({ error: error.message, code: error.code ?? null }, error.status as 400)
    }
    if (deps) logError(deps, `${c.req.method} ${c.req.routePath}`, error)
    return c.json({ error: 'Algo ha fallado.', code: null }, 500)
  })

  app.notFound((c) => c.json({ error: 'No existe.', code: 'not_found' }, 404))

  // Public pages: what the App Store listing and the app link to.
  const html = (c: Context, page: string) => c.html(page, 200, { 'cache-control': 'public, max-age=3600', 'x-content-type-options': 'nosniff' })
  app.get('/', (c) => html(c, landingPage(resolve(c)?.env.CONTACT_EMAIL)))
  app.get('/privacidad', (c) => html(c, privacyPage(resolve(c)?.env.CONTACT_EMAIL)))
  app.get('/normas', (c) => html(c, termsPage(resolve(c)?.env.CONTACT_EMAIL)))
  // Lets the iPhone app use the passkeys of this domain.
  app.get('/.well-known/apple-app-site-association', (c) => {
    const env = resolve(c)?.env
    if (!env?.APPLE_TEAM_ID || !env.APPLE_BUNDLE_ID) return c.json({ error: 'not_configured' }, 404)
    return c.json({ webcredentials: { apps: [`${env.APPLE_TEAM_ID}.${env.APPLE_BUNDLE_ID}`] } })
  })
  app.get('/soporte', (c) => html(c, supportPage(resolve(c)?.env.CONTACT_EMAIL)))

  const v1 = new Hono<{ Variables: Variables }>()

  v1.use('*', async (c, next) => {
    const deps = resolve(c)
    if (!deps) throw new HttpError(503, 'El servicio no está configurado.', { code: 'not_configured' })
    c.set('deps', deps)
    c.header('cache-control', 'no-store')
    await next()
  })

  /** Calls a database function and turns a refused rule into its HTTP answer. */
  async function call(c: Ctx, fn: string, args: Record<string, unknown>): Promise<Result> {
    const deps = c.get('deps')
    let result: Result
    try {
      result = await deps.db.call<Result>(fn, args)
    } catch (error) {
      if (error instanceof CodeError) throw ruleError(error.code, fn)
      throw error
    }
    if (typeof result?.error === 'string') throw ruleError(result.error, fn)
    return result
  }

  /** The same, for a signed-in caller. */
  function authed(c: Ctx, fn: string, args: Record<string, unknown> = {}): Promise<Result> {
    return call(c, fn, { p_sid: c.get('sid'), ...args })
  }

  /** What follows a change: events to open apps, Apple notices, files to delete. Never fails the request. */
  function after(c: Ctx, result: Result, fromMessage?: Record<string, unknown>) {
    const deps = c.get('deps')
    const { events, push, deletePaths, ...rest } = result
    if (Array.isArray(events) && events.length > 0) {
      for (const [userId, list] of byAccount(events as Addressed[])) {
        deps.defer(deps.live.deliver(userId, list).catch((error) => logError(deps, 'live.deliver', error, userId)))
      }
    }
    if (Array.isArray(push) && push.length > 0) deps.defer(sendNotices(deps, push as PushEntry[], fromMessage).catch((error) => logError(deps, 'push.send', error)))
    if (Array.isArray(deletePaths) && deletePaths.length > 0) {
      deps.defer(deps.storage.remove(deletePaths as string[]).catch((error) => logError(deps, 'storage.remove', error)))
    }
    return rest
  }

  const requireSession = async (c: Ctx, next: () => Promise<void>) => {
    const header = c.req.header('authorization') ?? ''
    const token = header.startsWith('Bearer ') ? header.slice(7).trim() : ''
    if (token.length < 20 || token.length > 200) throw ruleError('unauthorized', 'auth')
    c.set('sid', await sha256Hex(token))
    await next()
  }

  // -------------------------------------------------------------------------
  // Signing in
  // -------------------------------------------------------------------------

  v1.get('/config', (c) => {
    const { env } = c.get('deps')
    return c.json({
      minAge: 13,
      contactEmail: env.CONTACT_EMAIL ?? null,
      passkeyDomain: env.PASSKEY_RP_ID ?? null,
      googleClientIds: (env.GOOGLE_CLIENT_IDS ?? '').split(',').map((id) => id.trim()).filter(Boolean),
      maxBlobBytes: MAX_BLOB_BYTES,
      maxAvatarBytes: MAX_AVATAR_BYTES,
    })
  })

  /** The caller's network, as a print that changes every day. Null on a laptop, where Cloudflare does not say. */
  async function network(c: Ctx): Promise<string | null> {
    const address = c.req.header('cf-connecting-ip')
    return address ? networkPrint(c.get('deps').env, address) : null
  }

  /** A suspended account gets no way in, only a short session to delete itself (see cx_sign_in). */
  function signedIn(c: Ctx, token: string, result: Result) {
    if (result.suspended === true) {
      const refusal = ruleError('suspended', 'auth')
      return c.json({ error: refusal.message, code: refusal.code, token, expiresIn: SUSPENDED_TTL_SECONDS }, 403)
    }
    return c.json({ token, expiresIn: SESSION_TTL_SECONDS, user: result.user, isNew: result.isNew })
  }

  async function openSession(c: Ctx, identity: Identity, device: string | null, appleRefresh: string | null) {
    const token = newToken()
    const result = await call(c, 'cx_enter', {
      p_provider: identity.provider,
      p_subject: identity.subject,
      p_email: identity.email,
      p_token_hash: await sha256Hex(token),
      p_device: device ?? '',
      p_ttl_s: SESSION_TTL_SECONDS,
      p_apple_refresh: appleRefresh,
      p_prints: await identityPrints(c.get('deps').env, [identity]),
      p_from: await network(c),
    })
    return signedIn(c, token, result)
  }

  v1.post('/auth/apple', async (c) => {
    const deps = c.get('deps')
    const body = await jsonBody(c)
    if (!deps.env.APPLE_BUNDLE_ID) throw new HttpError(503, 'El inicio de sesión con Apple no está configurado.', { code: 'not_configured' })
    const identity = await verifyApple(body.identityToken, deps.env.APPLE_BUNDLE_ID, optionalText(body.nonce, 200), deps.fetcher)
    // The one-time code becomes a refresh token, kept sealed only to revoke the grant when the account is deleted.
    let refresh: string | null = null
    const keys = appleKeys(deps.env)
    const code = optionalText(body.authorizationCode, 2000)
    if (keys && code && deps.env.TOKEN_SEAL_KEY) {
      try {
        const granted = await appleRefreshToken(code, keys, deps.fetcher)
        if (granted) refresh = await seal(granted, deps.env.TOKEN_SEAL_KEY)
      } catch (error) {
        logError(deps, 'auth.apple.exchange', error)
      }
    }
    return openSession(c, identity, optionalText(body.device, 80), refresh)
  })

  v1.post('/auth/google', async (c) => {
    const deps = c.get('deps')
    const body = await jsonBody(c)
    const clientIds = (deps.env.GOOGLE_CLIENT_IDS ?? '').split(',').map((id) => id.trim()).filter(Boolean)
    if (clientIds.length === 0) throw new HttpError(503, 'El inicio de sesión con Google no está configurado.', { code: 'not_configured' })
    const identity = await verifyGoogle(body.idToken, clientIds, deps.fetcher)
    return openSession(c, identity, optionalText(body.device, 80), null)
  })

  // Passkeys. Each step starts with a challenge that is good once and for five minutes.
  function passkeyDomain(c: Ctx): string {
    const domain = c.get('deps').env.PASSKEY_RP_ID
    if (!domain) throw new HttpError(503, 'Las passkeys no están configuradas.', { code: 'not_configured' })
    return domain
  }

  // "register" makes a new account with a passkey; "login" enters one that has it.
  v1.post('/auth/passkey/challenge', async (c) => {
    const rpId = passkeyDomain(c)
    const body = await jsonBody(c)
    if (body.kind !== 'register' && body.kind !== 'login') bad()
    const from = await network(c)
    if (from) await call(c, 'cx_challenge_gate', { p_from: from })
    const challenge = newChallenge()
    await call(c, 'cx_passkey_challenge', { p_sid: null, p_kind: body.kind, p_challenge: challenge })
    // A new account has no name yet: the phone shows this one next to the passkey.
    return c.json({ challenge, rpId, userId: body.kind === 'register' ? newChallenge().slice(0, 22) : null })
  })

  v1.post('/auth/passkey/register', async (c) => {
    const rpId = passkeyDomain(c)
    const body = await jsonBody(c)
    const challenge = text(body.challenge, 64)
    const passkey = await verifyRegistration({ clientDataJSON: body.clientDataJSON, attestationObject: body.attestationObject }, challenge, rpId)
    const token = newToken()
    const result = await call(c, 'cx_passkey_enter', {
      p_challenge: challenge, p_credential_id: passkey.credentialId, p_public_key: passkey.publicKey, p_sign_count: passkey.signCount,
      p_token_hash: await sha256Hex(token), p_device: optionalText(body.device, 80) ?? '', p_ttl_s: SESSION_TTL_SECONDS,
      p_prints: await identityPrints(c.get('deps').env, [{ provider: 'passkey', subject: passkey.credentialId, email: null }]), p_from: await network(c),
    })
    return signedIn(c, token, result)
  })

  v1.post('/auth/passkey/login', async (c) => {
    const rpId = passkeyDomain(c)
    const body = await jsonBody(c)
    const challenge = text(body.challenge, 64)
    const id = credentialId(body.credentialId)
    const known = (await c.get('deps').db.call<{ publicKey: string; signCount: number } | null>('cx_passkey_get', { p_credential_id: id })) ?? null
    if (!known) throw new HttpError(400, 'Esa passkey no es de ninguna cuenta de Connectify.', { code: 'passkey_unknown' })
    const { signCount } = await verifyAssertion({ clientDataJSON: body.clientDataJSON, authenticatorData: body.authenticatorData, signature: body.signature }, known.publicKey, challenge, rpId)
    const token = newToken()
    const result = await call(c, 'cx_passkey_login', {
      p_challenge: challenge, p_credential_id: id, p_sign_count: signCount,
      p_token_hash: await sha256Hex(token), p_device: optionalText(body.device, 80) ?? '', p_ttl_s: SESSION_TTL_SECONDS,
    })
    return signedIn(c, token, result)
  })

  // Only on a laptop and in tests: there is no Apple or Google there.
  v1.post('/auth/dev', async (c) => {
    if (c.get('deps').env.DEV_LOGIN !== '1') throw ruleError('not_found', 'auth.dev')
    const body = await jsonBody(c)
    const subject = text(body.subject, 100)
    if (subject.length === 0) bad()
    return openSession(c, { provider: 'google', subject: `dev:${subject}`, email: optionalText(body.email, 254) }, optionalText(body.device, 80), null)
  })

  v1.use('*', async (c, next) => {
    if (c.req.path.startsWith('/v1/auth/') || c.req.path === '/v1/config') return next()
    return requireSession(c, next)
  })

  v1.post('/sign-out', async (c) => c.json(await authed(c, 'cx_sign_out')))

  // -------------------------------------------------------------------------
  // The account
  // -------------------------------------------------------------------------

  v1.get('/me', async (c) => c.json(await authed(c, 'cx_me', { p_ttl_s: SESSION_TTL_SECONDS })))

  // Passkeys of the account: see them, add one, take one off.
  v1.get('/me/passkeys', async (c) => c.json(await authed(c, 'cx_passkeys')))

  v1.post('/me/passkeys/challenge', async (c) => {
    const rpId = passkeyDomain(c)
    const challenge = newChallenge()
    const mine = await authed(c, 'cx_passkey_challenge', { p_kind: 'register', p_challenge: challenge })
    return c.json({ challenge, rpId, userId: mine.userId, username: mine.username, displayName: mine.displayName, exclude: mine.credentialIds })
  })

  v1.post('/me/passkeys', async (c) => {
    const rpId = passkeyDomain(c)
    const body = await jsonBody(c)
    const challenge = text(body.challenge, 64)
    const passkey = await verifyRegistration({ clientDataJSON: body.clientDataJSON, attestationObject: body.attestationObject }, challenge, rpId)
    return c.json(
      await authed(c, 'cx_passkey_register', {
        p_challenge: challenge, p_credential_id: passkey.credentialId, p_public_key: passkey.publicKey, p_sign_count: passkey.signCount,
        p_token_hash: '', p_device: optionalText(body.device, 80) ?? '', p_ttl_s: SESSION_TTL_SECONDS,
      }),
    )
  })

  v1.delete('/me/passkeys/:id', async (c) => c.json(await authed(c, 'cx_passkey_remove', { p_credential_id: credentialId(c.req.param('id')) })))

  v1.get('/username-free', async (c) => c.json(await authed(c, 'cx_username_free', { p_username: text(c.req.query('u'), 40) })))

  v1.post('/me/onboard', async (c) => {
    const body = await jsonBody(c)
    const birthDate = text(body.birthDate, 10)
    // Date.parse takes "2000-02-31" and rolls it over: a real day reads back the same.
    const parsed = /^\d{4}-\d{2}-\d{2}$/.test(birthDate) ? new Date(`${birthDate}T00:00:00Z`) : null
    if (!parsed || Number.isNaN(parsed.getTime()) || parsed.toISOString().slice(0, 10) !== birthDate) throw ruleError('invalid_birth_date', 'onboard')
    return c.json(
      await authed(c, 'cx_onboard', {
        p_username: text(body.username, 40),
        p_birth_date: birthDate,
        p_display_name: optionalText(body.displayName, 80) ?? '',
        p_public_key: text(body.publicKey, 44),
        p_accept_terms: body.acceptTerms === true,
      }),
    )
  })

  v1.patch('/me', async (c) => {
    const body = await jsonBody(c)
    const patch: Record<string, unknown> = {}
    if ('username' in body) patch.username = text(body.username, 40)
    if ('displayName' in body) patch.displayName = optionalText(body.displayName, 80) ?? ''
    if ('bio' in body) patch.bio = optionalText(body.bio, 400) ?? ''
    if ('accentColor' in body) patch.accentColor = text(body.accentColor, 7).toLowerCase()
    if ('showLastSeen' in body) {
      if (typeof body.showLastSeen !== 'boolean') bad()
      patch.showLastSeen = body.showLastSeen
    }
    if ('avatarId' in body) patch.avatarId = body.avatarId === null ? null : uuid(body.avatarId)
    return c.json(after(c, await authed(c, 'cx_update_profile', { p_patch: patch })))
  })

  v1.put('/me/public-key', async (c) => {
    const body = await jsonBody(c)
    return c.json(after(c, await authed(c, 'cx_set_public_key', { p_public_key: text(body.publicKey, 44) })))
  })

  v1.post('/me/pin', async (c) => c.json(await authed(c, 'cx_regenerate_pin')))

  // The profile photo: a JPEG, stored without the camera's metadata.
  v1.put('/me/avatar', async (c) => {
    const deps = c.get('deps')
    const bytes = new Uint8Array(await c.req.arrayBuffer())
    if (bytes.length === 0 || bytes.length > MAX_AVATAR_BYTES) throw new HttpError(413, 'La foto es demasiado grande.', { code: 'too_large' })
    const clean = stripJpegMetadata(bytes)
    if (!clean) throw new HttpError(400, 'La foto tiene que ser un JPEG.', { code: 'invalid_media' })
    const me = await authed(c, 'cx_me', { p_ttl_s: SESSION_TTL_SECONDS })
    const id = crypto.randomUUID()
    const path = `avatars/${(me.user as { id: string }).id}/${id}.jpg`
    await deps.storage.put(path, clean, 'image/jpeg')
    try {
      await authed(c, 'cx_media_create', { p_id: id, p_kind: 'avatar', p_path: path, p_size: clean.length })
      return c.json(after(c, await authed(c, 'cx_update_profile', { p_patch: { avatarId: id } })))
    } catch (error) {
      deps.defer(deps.storage.remove([path]).catch(() => undefined))
      throw error
    }
  })

  v1.delete('/me', async (c) => {
    const deps = c.get('deps')
    // The prints are only kept if the account was reported or suspended (cx_close_account).
    const mine = await authed(c, 'cx_close_prepare')
    const identities = mine.identities as Array<{ provider: string; subject: string; email: string | null }>
    const result = await authed(c, 'cx_close_account', { p_prints: await identityPrints(deps.env, identities), p_identities: identities.length })
    const userId = mine.userId as string
    deps.defer(deps.live.forget(userId).catch((error) => logError(deps, 'account.delete.live', error)))
    // Apple asks that deleting the account also revokes its grant.
    const keys = appleKeys(deps.env)
    const sealed = Array.isArray(result.appleRefreshTokens) ? (result.appleRefreshTokens as string[]) : []
    if (keys && deps.env.TOKEN_SEAL_KEY) {
      const sealKey = deps.env.TOKEN_SEAL_KEY
      deps.defer(
        (async () => {
          for (const item of sealed) {
            const refresh = await unseal(item, sealKey)
            if (!refresh || !(await appleRevoke(refresh, keys, deps.fetcher))) logError(deps, 'account.delete.apple_revoke', new Error('Apple no ha revocado el acceso.'))
          }
        })().catch((error) => logError(deps, 'account.delete.apple_revoke', error)),
      )
    }
    const { appleRefreshTokens: _never, ...rest } = result
    return c.json(after(c, rest))
  })

  v1.post('/push', async (c) => {
    const body = await jsonBody(c)
    return c.json(
      await authed(c, 'cx_register_push', {
        p_token: text(body.token, 200).toLowerCase(),
        p_kind: body.kind === 'voip' ? 'voip' : 'alert',
        p_sandbox: body.sandbox === true,
      }),
    )
  })

  v1.delete('/push/:token', async (c) => c.json(await authed(c, 'cx_unregister_push', { p_token: text(c.req.param('token'), 200).toLowerCase() })))

  // -------------------------------------------------------------------------
  // Friends, blocks and reports
  // -------------------------------------------------------------------------

  v1.get('/friends', async (c) => c.json(await authed(c, 'cx_friends')))

  v1.post('/friends/requests', async (c) => {
    const body = await jsonBody(c)
    const username = optionalText(body.username, 40)
    const pin = optionalText(body.pin, 12)
    if ((username === null) === (pin === null)) bad()
    return c.json(after(c, await authed(c, 'cx_friend_request', { p_username: username, p_pin: pin })))
  })

  v1.post('/friends/:id/respond', async (c) => {
    const body = await jsonBody(c)
    if (typeof body.accept !== 'boolean') bad()
    return c.json(after(c, await authed(c, 'cx_friend_respond', { p_user_id: uuid(c.req.param('id')), p_accept: body.accept })))
  })

  v1.delete('/friends/:id', async (c) => c.json(after(c, await authed(c, 'cx_friend_remove', { p_user_id: uuid(c.req.param('id')) }))))

  v1.put('/friends/:id/favorite', async (c) => {
    const body = await jsonBody(c)
    return c.json(await authed(c, 'cx_favorite', { p_user_id: uuid(c.req.param('id')), p_on: body.on === true }))
  })

  v1.get('/blocks', async (c) => c.json(await authed(c, 'cx_blocks')))
  v1.put('/blocks/:id', async (c) => c.json(after(c, await authed(c, 'cx_block', { p_user_id: uuid(c.req.param('id')) }))))
  v1.delete('/blocks/:id', async (c) => c.json(await authed(c, 'cx_unblock', { p_user_id: uuid(c.req.param('id')) })))

  v1.post('/reports', async (c) => {
    const body = await jsonBody(c)
    const kind = text(body.targetKind, 10)
    const snapshot = body.snapshot === undefined || body.snapshot === null ? null : body.snapshot
    if (snapshot !== null && (typeof snapshot !== 'object' || JSON.stringify(snapshot).length > 12_000)) bad()
    return c.json(
      await authed(c, 'cx_report', {
        p_target_kind: kind,
        p_target_user_id: body.targetUserId == null ? null : uuid(body.targetUserId),
        p_conversation_id: body.conversationId == null ? null : uuid(body.conversationId),
        p_message_id: body.messageId == null ? null : uuid(body.messageId),
        p_reason: text(body.reason, 20),
        p_details: optionalText(body.details, 500),
        p_snapshot: snapshot,
      }),
    )
  })

  // A photo or voice note of a reported message, opened by the reporter's phone and sent because they agreed to.
  v1.post('/reports/:id/media', async (c) => {
    const deps = c.get('deps')
    const reportId = uuid(c.req.param('id'))
    const bytes = await blob(c)
    const type = c.req.header('content-type')
    // Checked by what the bytes are: moderation opens these files.
    const clean = type === 'image/jpeg' ? stripJpegMetadata(bytes) : type === 'audio/mp4' && isMp4(bytes) ? bytes : null
    if (!clean) throw ruleError('invalid_media', 'report.media')
    const id = crypto.randomUUID()
    const path = `reports/${reportId}/${id}.${type === 'image/jpeg' ? 'jpg' : 'm4a'}`
    // Noted first: if storing it fails halfway, the daily clean-up still knows of it.
    await authed(c, 'cx_report_attach', { p_report_id: reportId, p_id: id, p_path: path, p_type: type, p_size: clean.length })
    await deps.storage.put(path, clean, type as string)
    return c.json({ ok: true })
  })

  // -------------------------------------------------------------------------
  // Chats and groups
  // -------------------------------------------------------------------------

  v1.get('/conversations', async (c) => c.json(await authed(c, 'cx_conversations')))

  v1.post('/conversations/direct', async (c) => {
    const body = await jsonBody(c)
    return c.json(await authed(c, 'cx_open_direct', { p_user_id: uuid(body.userId) }))
  })

  v1.get('/conversations/:id', async (c) => c.json(await authed(c, 'cx_get_conversation', { p_conversation: uuid(c.req.param('id')) })))

  v1.patch('/conversations/:id', async (c) => {
    const body = await jsonBody(c)
    const patch: Record<string, unknown> = {}
    if ('mutedUntil' in body) {
      if (body.mutedUntil !== null && (typeof body.mutedUntil !== 'string' || Number.isNaN(Date.parse(body.mutedUntil)))) bad()
      patch.mutedUntil = body.mutedUntil === null ? null : new Date(body.mutedUntil as string).toISOString()
    }
    if ('archived' in body) {
      if (typeof body.archived !== 'boolean') bad()
      patch.archived = body.archived
    }
    if (body.clear === true) patch.clear = true
    return c.json(after(c, await authed(c, 'cx_conversation_prefs', { p_conversation: uuid(c.req.param('id')), p_patch: patch })))
  })

  v1.post('/groups', async (c) => {
    const body = await jsonBody(c)
    return c.json(
      after(
        c,
        await authed(c, 'cx_create_group', {
          p_id: uuid(body.id),
          p_title: text(body.title, 120),
          p_avatar_emoji: optionalText(body.avatarEmoji, 16),
          p_member_ids: uuids(body.memberIds, 49),
          p_keys: wrappedKeys(body.keys),
        }),
      ),
    )
  })

  v1.patch('/groups/:id', async (c) => {
    const body = await jsonBody(c)
    return c.json(
      after(c, await authed(c, 'cx_group_update', { p_conversation: uuid(c.req.param('id')), p_title: text(body.title, 120), p_avatar_emoji: optionalText(body.avatarEmoji, 16) })),
    )
  })

  function epoch(value: unknown): number {
    if (typeof value !== 'number' || !Number.isInteger(value) || value < 0 || value > 1_000_000) bad()
    return value as number
  }

  v1.post('/groups/:id/members', async (c) => {
    const body = await jsonBody(c)
    return c.json(
      after(
        c,
        await authed(c, 'cx_group_add', {
          p_conversation: uuid(c.req.param('id')),
          p_user_ids: uuids(body.userIds, 49),
          p_epoch: epoch(body.epoch),
          p_keys: wrappedKeys(body.keys),
        }),
      ),
    )
  })

  // Leaving sends no body. The owner removing someone sends the new key for the rest.
  v1.delete('/groups/:id/members/:userId', async (c) => {
    const body = (await c.req.json().catch(() => null)) as Record<string, unknown> | null
    const keys = body && 'keys' in body ? wrappedKeys(body.keys) : null
    return c.json(
      after(
        c,
        await authed(c, 'cx_group_remove', {
          p_conversation: uuid(c.req.param('id')),
          p_user_id: uuid(c.req.param('userId')),
          p_epoch: keys ? epoch(body?.epoch) : 0,
          p_keys: keys,
        }),
      ),
    )
  })

  v1.post('/groups/:id/rotate', async (c) => {
    const body = await jsonBody(c)
    return c.json(after(c, await authed(c, 'cx_group_rotate', { p_conversation: uuid(c.req.param('id')), p_epoch: epoch(body.epoch), p_keys: wrappedKeys(body.keys) })))
  })

  v1.get('/groups/:id/keys', async (c) => c.json(await authed(c, 'cx_group_keys', { p_conversation: uuid(c.req.param('id')) })))

  // -------------------------------------------------------------------------
  // This device and what is on its way to it
  // -------------------------------------------------------------------------

  // The app sends the id it made on first launch, after signing in and every time it opens.
  v1.put('/device', async (c) => {
    const body = await jsonBody(c)
    return c.json(await authed(c, 'cx_device', { p_device: uuid(body.id), p_name: optionalText(body.name, 80) }))
  })

  // What this device has not confirmed yet, oldest first.
  v1.get('/queue', async (c) => {
    const afterId = c.req.query('after')
    const limit = c.req.query('limit')
    if (afterId !== undefined && !/^\d{1,18}$/.test(afterId)) bad()
    if (limit !== undefined && !/^\d{1,3}$/.test(limit)) bad()
    return c.json(await authed(c, 'cx_queue', { p_after: afterId === undefined ? 0 : Number(afterId), p_limit: limit === undefined ? 200 : Number(limit) }))
  })

  // "It is on my disk": the server forgets those items, and their files once nobody waits for them.
  v1.post('/queue/ack', async (c) => {
    const body = await jsonBody(c)
    return c.json(after(c, await authed(c, 'cx_ack', { p_ids: uuids(body.ids, 500) })))
  })

  // -------------------------------------------------------------------------
  // Messages
  // -------------------------------------------------------------------------

  // What changed since the phone last asked, across all its chats. "since" and "after" are the
  // ones of the previous answer, sent back as they came.
  v1.get('/sync', async (c) => {
    const since = c.req.query('since')
    const afterSeq = c.req.query('after')
    const limit = c.req.query('limit')
    if (since !== undefined && (since.length > 40 || Number.isNaN(Date.parse(since)))) bad()
    if (afterSeq !== undefined && !/^\d{1,18}$/.test(afterSeq)) bad()
    if (limit !== undefined && !/^\d{1,3}$/.test(limit)) bad()
    return c.json(
      await authed(c, 'cx_sync', { p_since: since ?? null, p_after: afterSeq === undefined ? 0 : Number(afterSeq), p_limit: limit === undefined ? 200 : Number(limit) }),
    )
  })

  // Which messages of a chat still stand, for the phone to drop the rest.
  v1.get('/conversations/:id/seqs', async (c) => {
    const from = c.req.query('from')
    if (from !== undefined && !/^\d{1,18}$/.test(from)) bad()
    return c.json(await authed(c, 'cx_message_seqs', { p_conversation: uuid(c.req.param('id')), p_from: from === undefined ? null : Number(from) }))
  })

  v1.get('/conversations/:id/messages', async (c) => {
    const before = c.req.query('before')
    const limit = c.req.query('limit')
    if (before !== undefined && !/^\d{1,18}$/.test(before)) bad()
    if (limit !== undefined && !/^\d{1,3}$/.test(limit)) bad()
    return c.json(
      await authed(c, 'cx_messages', { p_conversation: uuid(c.req.param('id')), p_before: before === undefined ? null : Number(before), p_limit: limit === undefined ? 50 : Number(limit) }),
    )
  })

  v1.post('/conversations/:id/messages', async (c) => {
    const body = await jsonBody(c)
    const versions = body.keyVersions === undefined ? [] : body.keyVersions
    if (!Array.isArray(versions) || versions.length > 2 || versions.some((v) => typeof v !== 'number' || !Number.isInteger(v) || v < 0)) bad()
    const result = await authed(c, 'cx_send', {
      p_conversation: uuid(c.req.param('id')),
      p_client_id: uuid(body.clientId),
      p_ciphertext: ciphertext(body.ciphertext, 24_000),
      p_epoch: body.epoch === undefined ? 0 : epoch(body.epoch),
      p_key_versions: versions,
      p_media_ids: body.mediaIds === undefined ? [] : uuids(body.mediaIds, 10),
      p_ephemeral: body.ephemeral === true,
    })
    return c.json(after(c, result, result.message as Record<string, unknown>))
  })

  v1.post('/conversations/:id/read', async (c) => {
    const body = (await c.req.json().catch(() => ({}))) as Record<string, unknown>
    // "through": the date of the newest message this phone has, so nothing it has not received counts as read.
    const through = body?.through
    if (through !== undefined && through !== null && (typeof through !== 'string' || through.length > 40 || Number.isNaN(Date.parse(through)))) bad()
    return c.json(
      after(
        c,
        await authed(c, 'cx_mark_through', {
          p_conversation: uuid(c.req.param('id')),
          p_read: body?.read !== false,
          p_through: typeof through === 'string' ? new Date(through).toISOString() : null,
        }),
      ),
    )
  })

  // "Typing…": relayed to whoever is in the chat, never stored.
  v1.post('/conversations/:id/typing', async (c) => {
    const deps = c.get('deps')
    const conversationId = uuid(c.req.param('id'))
    const targets = await authed(c, 'cx_typing_targets', { p_conversation: conversationId })
    const event = { type: 'typing', conversationId, userId: targets.userId as string }
    for (const to of targets.to as string[]) deps.defer(deps.live.deliver(to, [event], true).catch(() => undefined))
    return c.json({ ok: true })
  })

  // What is done to a message of a 1 to 1 chat: edit, delete for both, react, delete for me, open a
  // photo that goes away. It reaches every device through its queue; the server stores none of it.
  v1.post('/conversations/:id/actions', async (c) => {
    const body = await jsonBody(c)
    const kind = text(body.kind, 10)
    if (!['edit', 'delete', 'reaction', 'hide', 'clear', 'expire'].includes(kind)) bad()
    const versions = body.keyVersions === undefined ? [] : body.keyVersions
    if (!Array.isArray(versions) || versions.length > 2 || versions.some((v) => typeof v !== 'number' || !Number.isInteger(v) || v < 0)) bad()
    // Deleting for me and emptying the chat say which messages only inside the seal.
    const own = kind === 'hide' || kind === 'clear'
    if (own && (body.messageId !== undefined || body.messageIds !== undefined)) bad()
    const ids = own ? [] : [uuid(body.messageId)]
    const sealed = body.ciphertext === undefined || body.ciphertext === null ? null : ciphertext(body.ciphertext, kind === 'edit' || kind === 'hide' ? 24_000 : 400)
    return c.json(
      after(
        c,
        await authed(c, 'cx_act', {
          p_conversation: uuid(c.req.param('id')),
          p_kind: kind,
          p_client_id: uuid(body.clientId),
          p_message_ids: ids,
          p_ciphertext: sealed,
          p_key_versions: versions,
        }),
      ),
    )
  })

  v1.post('/messages/hide', async (c) => {
    const body = await jsonBody(c)
    return c.json(await authed(c, 'cx_hide', { p_message_ids: uuids(body.ids, 200) }))
  })

  v1.delete('/messages/:id', async (c) => c.json(after(c, await authed(c, 'cx_unsend', { p_message_id: uuid(c.req.param('id')) }))))

  v1.put('/messages/:id/reaction', async (c) => {
    const body = await jsonBody(c)
    return c.json(
      after(
        c,
        await authed(c, 'cx_react', {
          p_message_id: uuid(c.req.param('id')),
          p_ciphertext: body.ciphertext === null ? null : ciphertext(body.ciphertext, 400),
          p_epoch: body.epoch === undefined ? 0 : epoch(body.epoch),
        }),
      ),
    )
  })

  v1.post('/messages/:id/expire', async (c) => c.json(after(c, await authed(c, 'cx_expire', { p_message_id: uuid(c.req.param('id')) }))))

  // -------------------------------------------------------------------------
  // Files: photos and voice notes, encrypted on the phone before they get here
  // -------------------------------------------------------------------------

  v1.post('/media', async (c) => {
    const deps = c.get('deps')
    const bytes = await blob(c)
    const me = await authed(c, 'cx_me', { p_ttl_s: SESSION_TTL_SECONDS })
    const id = crypto.randomUUID()
    const path = `blobs/${(me.user as { id: string }).id}/${id}`
    await deps.storage.put(path, bytes, 'application/octet-stream')
    try {
      return c.json(await authed(c, 'cx_media_create', { p_id: id, p_kind: 'blob', p_path: path, p_size: bytes.length }))
    } catch (error) {
      deps.defer(deps.storage.remove([path]).catch(() => undefined))
      throw error
    }
  })

  v1.get('/media/:id', async (c) => {
    const deps = c.get('deps')
    const access = await authed(c, 'cx_media_access', { p_id: uuid(c.req.param('id')) })
    const file = await deps.storage.get(access.path as string)
    if (!file) throw ruleError('not_found', 'media.get')
    const headers: Record<string, string> = {
      'content-type': access.kind === 'avatar' ? 'image/jpeg' : 'application/octet-stream',
      // A file never changes under its id.
      'cache-control': 'private, max-age=31536000, immutable',
      'x-content-type-options': 'nosniff',
    }
    if (file.size !== null) headers['content-length'] = String(file.size)
    return new Response(file.body as ConstructorParameters<typeof Response>[0], { headers })
  })

  // -------------------------------------------------------------------------
  // Live: the socket, who is online, and the relay for calls
  // -------------------------------------------------------------------------

  v1.get('/live', async (c) => {
    const deps = c.get('deps')
    const me = await authed(c, 'cx_me', { p_ttl_s: SESSION_TTL_SECONDS })
    return deps.live.connect((me.user as { id: string }).id, c.req.raw)
  })

  // Whether the other person of a 1 to 1 chat is online. Asking again every two minutes keeps the updates coming.
  v1.get('/conversations/:id/presence', async (c) => {
    const deps = c.get('deps')
    const targets = await authed(c, 'cx_typing_targets', { p_conversation: uuid(c.req.param('id')) })
    const others = targets.to as string[]
    if (others.length !== 1) return c.json({ online: false, lastSeenAt: null })
    return c.json(await deps.live.presence(others[0]!, targets.userId as string))
  })

  v1.get('/ice', async (c) => {
    const deps = c.get('deps')
    await authed(c, 'cx_me', { p_ttl_s: SESSION_TTL_SECONDS })
    return c.json({ iceServers: await iceServers(deps.env, (error) => logError(deps, 'call.turn', error), deps.fetcher) })
  })

  app.route('/v1', v1)
  return app
}

// ---------------------------------------------------------------------------
// Apple notices
// ---------------------------------------------------------------------------

type PushEntry = { userId: string; kind: 'message' | 'friend_request' | 'friend_accepted'; fromId: string; conversationId?: string; messageId?: string; group?: boolean }
type PushTargets = { from: { id: string; username: string; displayName: string } | null; devices: Array<{ userId: string; token: string; sandbox: boolean }> }

/**
 * The server cannot read a message, so the text is generic. The encrypted message
 * rides along and the app's notification extension decrypts it on the phone.
 */
async function sendNotices(deps: Deps, entries: PushEntry[], message?: Record<string, unknown>) {
  const keys = apnsKeys(deps.env)
  const first = entries[0]
  if (!keys || !first) return
  const targets = await deps.db.call<PushTargets>('cx_push_targets', { p_user_ids: entries.map((entry) => entry.userId), p_from: first.fromId })
  if (targets.devices.length === 0) return
  const from = targets.from?.displayName ?? 'Connectify'
  const notice: Notice =
    first.kind === 'message'
      ? {
          title: first.group ? 'Connectify' : from,
          body: 'Nuevo mensaje',
          threadId: first.conversationId ?? 'chats',
          data: {
            kind: 'message',
            conversationId: first.conversationId,
            messageId: first.messageId,
            senderId: first.fromId,
            epoch: message?.epoch ?? 0,
            keyVersions: message?.keyVersions ?? [],
            ciphertext: message?.ciphertext ?? null,
          },
        }
      : {
          title: from,
          body: first.kind === 'friend_request' ? 'Quiere añadirte a sus contactos.' : 'Aceptó tu solicitud.',
          threadId: 'contacts',
          data: { kind: first.kind, userId: first.fromId },
        }
  await Promise.allSettled(
    targets.devices.map(async (device) => {
      try {
        await deliverApns({ token: device.token, sandbox: device.sandbox }, notice, keys, deps.fetcher)
      } catch (error) {
        if (isDeadDevice(error)) await deps.db.call('cx_drop_push_token', { p_token: device.token }).catch(() => undefined)
        else logError(deps, 'push.apns', error, device.userId)
      }
    }),
  )
}
