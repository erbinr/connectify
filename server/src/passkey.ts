/**
 * Passkeys (WebAuthn), checked by hand with Web Crypto: the Worker needs only the two checks an
 * iPhone passkey calls for. A passkey is an ES256 key pair the phone keeps; the server stores the
 * public half and asks for a signature over a challenge it has just made up.
 */
import { HttpError } from './errors.ts'

type Bytes = Uint8Array<ArrayBuffer>

const invalid = (why: string) => new HttpError(400, 'No pudimos comprobar tu passkey. Inténtalo otra vez.', { code: 'passkey_invalid', point: 'passkey', context: { why } })

const fromB64url = (text: unknown, max = 4096): Bytes => {
  if (typeof text !== 'string' || text.length === 0 || text.length > max || !/^[A-Za-z0-9_-]+$/.test(text)) throw invalid('encoding')
  return Uint8Array.from(Buffer.from(text, 'base64url'))
}
const toB64url = (bytes: Uint8Array) => Buffer.from(bytes).toString('base64url')
const sha256 = async (bytes: Uint8Array): Promise<Bytes> => new Uint8Array(await crypto.subtle.digest('SHA-256', bytes as Bytes))
const same = (a: Uint8Array, b: Uint8Array) => a.length === b.length && a.every((value, index) => value === b[index])

export function newChallenge(): string {
  return toB64url(crypto.getRandomValues(new Uint8Array(32)))
}

// ---------------------------------------------------------------------------
// CBOR, only what an attestation carries: whole numbers, byte and text strings, lists and maps.
// ---------------------------------------------------------------------------

type Cbor = number | Uint8Array | string | Cbor[] | Map<number | string, Cbor> | boolean | null

function readCbor(data: Uint8Array, start: number, depth = 0): [Cbor, number] {
  if (depth > 8 || start >= data.length) throw invalid('cbor')
  const first = data[start]!
  const major = first >> 5
  const info = first & 31
  let at = start + 1
  let value = info
  if (info >= 24 && info <= 26) {
    const size = 1 << (info - 24)
    if (at + size > data.length) throw invalid('cbor')
    value = 0
    for (let i = 0; i < size; i++) value = value * 256 + data[at + i]!
    at += size
  } else if (info > 26 && !(major === 7 && info === 31)) {
    throw invalid('cbor')
  }
  switch (major) {
    case 0:
      return [value, at]
    case 1:
      return [-1 - value, at]
    case 2:
    case 3: {
      if (at + value > data.length) throw invalid('cbor')
      const slice = data.subarray(at, at + value)
      return [major === 2 ? slice : new TextDecoder().decode(slice), at + value]
    }
    case 4: {
      if (value > 64) throw invalid('cbor')
      const items: Cbor[] = []
      for (let i = 0; i < value; i++) {
        const [item, next] = readCbor(data, at, depth + 1)
        items.push(item)
        at = next
      }
      return [items, at]
    }
    case 5: {
      if (value > 64) throw invalid('cbor')
      const map = new Map<number | string, Cbor>()
      for (let i = 0; i < value; i++) {
        const [key, afterKey] = readCbor(data, at, depth + 1)
        if (typeof key !== 'number' && typeof key !== 'string') throw invalid('cbor')
        const [item, next] = readCbor(data, afterKey, depth + 1)
        map.set(key, item)
        at = next
      }
      return [map, at]
    }
    case 7:
      if (info === 20) return [false, at]
      if (info === 21) return [true, at]
      if (info === 22) return [null, at]
      throw invalid('cbor')
    default:
      throw invalid('cbor')
  }
}

// ---------------------------------------------------------------------------
// The two checks
// ---------------------------------------------------------------------------

type ClientData = { type?: unknown; challenge?: unknown; origin?: unknown }

function checkClientData(raw: Uint8Array, type: string, challenge: string, rpId: string) {
  let parsed: ClientData
  try {
    parsed = JSON.parse(new TextDecoder().decode(raw)) as ClientData
  } catch {
    throw invalid('client_data')
  }
  if (parsed.type !== type) throw invalid('type')
  if (parsed.challenge !== challenge) throw invalid('challenge')
  // An iPhone app signs as the website it is associated with.
  if (parsed.origin !== `https://${rpId}`) throw invalid('origin')
}

/** The fixed start of the authenticator data: who it is for, and that the person was verified. */
async function checkAuthenticatorData(data: Uint8Array, rpId: string): Promise<{ flags: number; signCount: number }> {
  if (data.length < 37) throw invalid('auth_data')
  if (!same(data.subarray(0, 32), await sha256(new TextEncoder().encode(rpId)))) throw invalid('rp')
  const flags = data[32]!
  // Present (0x01) and verified with Face ID, Touch ID or the code (0x04).
  if ((flags & 0x01) === 0 || (flags & 0x04) === 0) throw invalid('not_verified')
  const signCount = ((data[33]! << 24) | (data[34]! << 16) | (data[35]! << 8) | data[36]!) >>> 0
  return { flags, signCount }
}

export type NewPasskey = { credentialId: string; publicKey: string; signCount: number }

/** A passkey just made on the phone. Answers what to store. */
export async function verifyRegistration(input: { clientDataJSON: unknown; attestationObject: unknown }, challenge: string, rpId: string): Promise<NewPasskey> {
  checkClientData(fromB64url(input.clientDataJSON), 'webauthn.create', challenge, rpId)
  const [attestation] = readCbor(fromB64url(input.attestationObject, 8192), 0)
  const authData = attestation instanceof Map ? attestation.get('authData') : null
  if (!(authData instanceof Uint8Array)) throw invalid('attestation')
  const { flags, signCount } = await checkAuthenticatorData(authData, rpId)
  if ((flags & 0x40) === 0 || authData.length < 55) throw invalid('no_credential')
  const idLength = (authData[53]! << 8) | authData[54]!
  if (idLength < 16 || idLength > 1023 || authData.length < 55 + idLength) throw invalid('credential_id')
  const credentialId = authData.subarray(55, 55 + idLength)
  const [key] = readCbor(authData, 55 + idLength)
  if (!(key instanceof Map)) throw invalid('key')
  const x = key.get(-2)
  const y = key.get(-3)
  // EC2 (kty 2), ES256 (alg -7), P-256 (crv 1): what every passkey of an iPhone is.
  if (key.get(1) !== 2 || key.get(3) !== -7 || key.get(-1) !== 1 || !(x instanceof Uint8Array) || !(y instanceof Uint8Array) || x.length !== 32 || y.length !== 32) {
    throw invalid('key_type')
  }
  const point = new Uint8Array(65)
  point[0] = 4
  point.set(x, 1)
  point.set(y, 33)
  try {
    await crypto.subtle.importKey('raw', point, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify'])
  } catch {
    throw invalid('key_point')
  }
  return { credentialId: toB64url(credentialId), publicKey: Buffer.from(point).toString('base64'), signCount }
}

/** ASN.1 DER "SEQUENCE { r, s }" to the 64 bytes Web Crypto wants. */
function derToRaw(der: Uint8Array): Bytes {
  const fail = () => invalid('signature')
  if (der.length < 8 || der.length > 80 || der[0] !== 0x30 || der[1] !== der.length - 2) throw fail()
  const out = new Uint8Array(64)
  let at = 2
  for (const offset of [0, 32]) {
    if (der[at] !== 0x02) throw fail()
    const length = der[at + 1]!
    let number = der.subarray(at + 2, at + 2 + length)
    if (number.length !== length || length === 0 || length > 33) throw fail()
    while (number.length > 32) {
      if (number[0] !== 0) throw fail()
      number = number.subarray(1)
    }
    out.set(number, offset + 32 - number.length)
    at += 2 + length
  }
  if (at !== der.length) throw fail()
  return out
}

/** A signature made with a passkey this server knows. Answers the counter the phone reported. */
export async function verifyAssertion(
  input: { clientDataJSON: unknown; authenticatorData: unknown; signature: unknown },
  publicKey: string,
  challenge: string,
  rpId: string,
): Promise<{ signCount: number }> {
  const clientData = fromB64url(input.clientDataJSON)
  checkClientData(clientData, 'webauthn.get', challenge, rpId)
  const authData = fromB64url(input.authenticatorData)
  const { signCount } = await checkAuthenticatorData(authData, rpId)
  const hash = await sha256(clientData)
  const signed = new Uint8Array(authData.length + hash.length)
  signed.set(authData, 0)
  signed.set(hash, authData.length)
  const key = await crypto.subtle.importKey('raw', Uint8Array.from(Buffer.from(publicKey, 'base64')), { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify'])
  const ok = await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, derToRaw(fromB64url(input.signature, 200)), signed)
  if (!ok) throw invalid('signature')
  return { signCount }
}

export function credentialId(value: unknown): string {
  return toB64url(fromB64url(value, 1400))
}
