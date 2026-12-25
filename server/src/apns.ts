/** Notices for the iOS app, straight to Apple (HTTP/2 API with a .p8 key). */

export type ApnsDevice = { token: string; sandbox: boolean }
export type ApnsKeys = { privateKey: string; keyId: string; teamId: string; topic: string }

/**
 * What a notice carries. The server cannot read messages, so the visible text is
 * generic; `data` brings the encrypted message and the app's notification
 * extension decrypts it on the phone and rewrites the text before it shows.
 */
export type Notice = {
  title: string
  body: string
  /** Groups the notices of one chat. */
  threadId: string
  data: Record<string, unknown>
}

const HOSTS = { production: 'https://api.push.apple.com', sandbox: 'https://api.sandbox.push.apple.com' }
/** A phone that is off gets the notice if it comes back within 12 hours. */
const EXPIRY_SECONDS = 60 * 60 * 12
/** Apple takes a provider token for an hour and rejects one renewed more often than every 20 minutes. */
const TOKEN_WINDOW_SECONDS = 30 * 60
const TIMEOUT_MS = 10_000
/** Apple's limit for the whole payload is 4096 bytes. */
export const MAX_PAYLOAD_BYTES = 4096

export class ApnsError extends Error {
  readonly statusCode: number
  readonly reason: string
  constructor(statusCode: number, reason: string) {
    super(`APNs ${statusCode}: ${reason}`)
    this.name = 'ApnsError'
    this.statusCode = statusCode
    this.reason = reason
  }
}

/** Apple will never take this token again: the app was removed, or it belongs to another app or environment. */
export function isDeadDevice(error: unknown): boolean {
  return error instanceof ApnsError && (error.statusCode === 410 || error.reason === 'BadDeviceToken' || error.reason === 'DeviceTokenNotForTopic' || error.reason === 'Unregistered')
}

export function apnsUrl(device: ApnsDevice): string {
  return `${device.sandbox ? HOSTS.sandbox : HOSTS.production}/3/device/${device.token}`
}

export function apnsRequest(notice: Notice, topic: string, now = Date.now()): { headers: Record<string, string>; body: string } {
  const aps = { alert: { title: notice.title, body: notice.body }, sound: 'default', 'thread-id': notice.threadId, 'mutable-content': 1 }
  let body = JSON.stringify({ aps, ...notice.data })
  // Too big with the encrypted message inside: send without it and the app fetches it.
  if (new TextEncoder().encode(body).length > MAX_PAYLOAD_BYTES) {
    const { ciphertext: _dropped, ...rest } = notice.data
    body = JSON.stringify({ aps, ...rest })
  }
  return {
    headers: {
      'content-type': 'application/json',
      'apns-topic': topic,
      'apns-push-type': 'alert',
      'apns-priority': '10',
      'apns-expiration': String(Math.floor(now / 1000) + EXPIRY_SECONDS),
    },
    body,
  }
}

let cached: { id: string; jwt: Promise<string> } | null = null

export function resetApnsTokenForTests() {
  cached = null
}

function providerToken(keys: ApnsKeys, now = Date.now()): Promise<string> {
  const issuedAt = Math.floor(now / 1000 / TOKEN_WINDOW_SECONDS) * TOKEN_WINDOW_SECONDS
  const id = `${keys.teamId}:${keys.keyId}:${issuedAt}`
  if (cached?.id === id) return cached.jwt
  const jwt = signToken(keys, issuedAt)
  cached = { id, jwt }
  jwt.catch(() => {
    if (cached?.jwt === jwt) cached = null
  })
  return jwt
}

async function signToken(keys: ApnsKeys, issuedAt: number): Promise<string> {
  const head = Buffer.from(JSON.stringify({ alg: 'ES256', kid: keys.keyId })).toString('base64url')
  const claims = Buffer.from(JSON.stringify({ iss: keys.teamId, iat: issuedAt })).toString('base64url')
  let key: CryptoKey
  try {
    // Pasted into a dashboard, the line breaks can end up as spaces or as a literal "\n".
    const base64 = keys.privateKey.replace(/-----[^-]+-----/g, '').replace(/\\n/g, '').replace(/\s+/g, '')
    key = await crypto.subtle.importKey('pkcs8', Buffer.from(base64, 'base64'), { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign'])
  } catch {
    // Without the original error: it must never carry a piece of the key.
    throw new Error('APNS_KEY no es una clave .p8 válida.')
  }
  const signature = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, new TextEncoder().encode(`${head}.${claims}`))
  return `${head}.${claims}.${Buffer.from(signature).toString('base64url')}`
}

export async function deliverApns(device: ApnsDevice, notice: Notice, keys: ApnsKeys, fetcher: typeof fetch = fetch): Promise<void> {
  const { headers, body } = apnsRequest(notice, keys.topic)
  const response = await fetcher(apnsUrl(device), {
    method: 'POST',
    headers: { ...headers, authorization: `bearer ${await providerToken(keys)}` },
    body,
    signal: AbortSignal.timeout(TIMEOUT_MS),
  })
  if (response.ok) {
    await response.body?.cancel()
    return
  }
  const answer = (await response.json().catch(() => null)) as { reason?: unknown } | null
  throw new ApnsError(response.status, typeof answer?.reason === 'string' ? answer.reason.slice(0, 80) : 'sin motivo')
}
