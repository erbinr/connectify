/**
 * End-to-end encryption, protocol v1. Reference implementation.
 *
 * The phones do this; the server never does, except for the demo account, which
 * is a participant like any other and holds its own key. It lives here so the
 * protocol has one written definition and test vectors the iOS app must match
 * (docs/e2e.md, tests/e2e-vectors.json).
 *
 *   identity      X25519 key pair per account. The public half is in the profile.
 *   direct chat   key = HKDF-SHA256(X25519(mine, theirs), salt = chat id, info = "connectify/v1/direct")
 *   group chat    a random 32-byte group key per epoch, wrapped for each member with
 *                 HKDF-SHA256(X25519(wrapper, member), salt = chat id, info = "connectify/v1/group-wrap");
 *                 messages use HKDF-SHA256(group key, salt = chat id, info = "connectify/v1/group")
 *   sealing       AES-256-GCM, random 12-byte nonce. Output: 0x01 | nonce | ciphertext | tag.
 *                 The associated data ties each box to where it belongs, so it cannot be moved.
 *
 * There is no ratchet: a key that leaks opens that chat's past messages too.
 */

export const VERSION = 1
const encoder = new TextEncoder()

type Bytes = Uint8Array<ArrayBuffer>

export type KeyPair = { publicKey: string; privateKey: CryptoKey }

const b64 = (bytes: Bytes) => Buffer.from(bytes).toString('base64')
const unb64 = (text: string): Bytes => Uint8Array.from(Buffer.from(text, 'base64'))

export async function generateKeyPair(): Promise<KeyPair> {
  const pair = (await crypto.subtle.generateKey({ name: 'X25519' }, true, ['deriveBits'])) as unknown as { publicKey: CryptoKey; privateKey: CryptoKey }
  return { publicKey: b64(new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey))), privateKey: pair.privateKey }
}

/** From the 32 raw bytes of a private key, as the phone's keychain keeps it. */
export async function importKeyPair(privateRawBase64: string): Promise<KeyPair> {
  // PKCS#8 wrapping of a raw X25519 private key (RFC 8410).
  const prefix = Buffer.from('302e020100300506032b656e04220420', 'hex')
  const privateKey = await crypto.subtle.importKey('pkcs8', Buffer.concat([prefix, unb64(privateRawBase64)]), { name: 'X25519' }, true, ['deriveBits'])
  const jwk = await crypto.subtle.exportKey('jwk', privateKey)
  return { publicKey: b64(new Uint8Array(Buffer.from(jwk.x!, 'base64url'))), privateKey }
}

async function shared(mine: CryptoKey, theirPublic: string): Promise<Bytes> {
  const theirs = await crypto.subtle.importKey('raw', unb64(theirPublic), { name: 'X25519' }, false, [])
  return new Uint8Array(await crypto.subtle.deriveBits({ name: 'X25519', public: theirs }, mine, 256))
}

async function hkdf(secret: Bytes, salt: string, info: string): Promise<CryptoKey> {
  const material = await crypto.subtle.importKey('raw', secret, 'HKDF', false, ['deriveBits'])
  const bits = await crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt: encoder.encode(salt.toLowerCase()), info: encoder.encode(info) }, material, 256)
  return crypto.subtle.importKey('raw', bits, 'AES-GCM', false, ['encrypt', 'decrypt'])
}

export async function directKey(mine: CryptoKey, theirPublic: string, conversationId: string): Promise<CryptoKey> {
  return hkdf(await shared(mine, theirPublic), conversationId, 'connectify/v1/direct')
}

/** For what one device tells the same person's other devices ("delete for me", "empty the chat"). */
export async function selfKey(mine: CryptoKey, myPublic: string, conversationId: string): Promise<CryptoKey> {
  return hkdf(await shared(mine, myPublic), conversationId, 'connectify/v1/self')
}

export async function groupMessageKey(groupKey: Bytes, conversationId: string): Promise<CryptoKey> {
  return hkdf(groupKey, conversationId, 'connectify/v1/group')
}

export async function sealBytes(key: CryptoKey, plain: Bytes, aad: string, nonce: Bytes = crypto.getRandomValues(new Uint8Array(12))): Promise<Bytes> {
  const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce, additionalData: encoder.encode(aad) }, key, plain))
  const out = new Uint8Array(1 + 12 + sealed.length)
  out[0] = VERSION
  out.set(nonce, 1)
  out.set(sealed, 13)
  return out
}

/** Null when the box was not sealed with this key for this place, or was altered. */
export async function openBytes(key: CryptoKey, box: Bytes, aad: string): Promise<Bytes | null> {
  if (box.length < 1 + 12 + 16 || box[0] !== VERSION) return null
  try {
    return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv: box.slice(1, 13), additionalData: encoder.encode(aad) }, key, box.slice(13)))
  } catch {
    return null
  }
}

export const messageAad = (conversationId: string, senderId: string, clientId: string) => `${conversationId}|${senderId}|${clientId}`.toLowerCase()
export const reactionAad = (conversationId: string, userId: string, messageId: string) => `${conversationId}|${userId}|${messageId}|reaction`.toLowerCase()
export const wrapAad = (conversationId: string, epoch: number, memberId: string) => `${conversationId}|${epoch}|${memberId}|wrap`.toLowerCase()

/** What is inside a message once decrypted. */
export type Payload = {
  v: 1
  /**
   * In a 1 to 1 chat, "edit" and "delete" act on another message of the same author (target).
   * "hide" (delete for me) and "clear" (empty the chat) go only to the same person's other
   * devices, sealed with selfKey.
   */
  kind: 'text' | 'photo' | 'voice' | 'edit' | 'delete' | 'hide' | 'clear'
  text?: string
  /** The id of the message an edit or a delete is about. */
  target?: string
  /** hide: the ids of the messages to take out of this person's view. */
  targets?: string[]
  /** clear: everything in the chat up to this moment goes (Unix seconds, the date of the newest message the device had). */
  through?: number
  replyTo?: string
  effect?: string
  /** One entry per file: its id on the server and the key that opens it (base64, 32 bytes). */
  media?: Array<{ id: string; key: string; mime: string; width?: number; height?: number; thumbhash?: string; durationMs?: number; waveform?: number[] }>
}

export async function sealMessage(key: CryptoKey, payload: Payload, conversationId: string, senderId: string, clientId: string): Promise<string> {
  return b64(await sealBytes(key, encoder.encode(JSON.stringify(payload)), messageAad(conversationId, senderId, clientId)))
}

export async function openMessage(key: CryptoKey, ciphertext: string, conversationId: string, senderId: string, clientId: string): Promise<Payload | null> {
  const plain = await openBytes(key, unb64(ciphertext), messageAad(conversationId, senderId, clientId))
  if (!plain) return null
  try {
    const payload = JSON.parse(new TextDecoder().decode(plain)) as Payload
    return payload?.v === 1 ? payload : null
  } catch {
    return null
  }
}

/** A group key for one member, sealed by whoever made the epoch. */
export async function wrapGroupKey(wrapper: CryptoKey, memberPublic: string, groupKey: Bytes, conversationId: string, epoch: number, memberId: string): Promise<string> {
  const key = await hkdf(await shared(wrapper, memberPublic), conversationId, 'connectify/v1/group-wrap')
  return b64(await sealBytes(key, groupKey, wrapAad(conversationId, epoch, memberId)))
}

export async function unwrapGroupKey(mine: CryptoKey, wrapperPublic: string, wrapped: string, conversationId: string, epoch: number, myId: string): Promise<Bytes | null> {
  const key = await hkdf(await shared(mine, wrapperPublic), conversationId, 'connectify/v1/group-wrap')
  return openBytes(key, unb64(wrapped), wrapAad(conversationId, epoch, myId))
}

/** A photo or a voice note: sealed with its own random key, which travels inside the message. */
export async function sealFile(bytes: Bytes): Promise<{ blob: Bytes; key: string }> {
  const raw = crypto.getRandomValues(new Uint8Array(32))
  const key = await crypto.subtle.importKey('raw', raw, 'AES-GCM', false, ['encrypt'])
  return { blob: await sealBytes(key, bytes, 'connectify/v1/file'), key: b64(raw) }
}

export async function openFile(blob: Bytes, keyBase64: string): Promise<Bytes | null> {
  const key = await crypto.subtle.importKey('raw', unb64(keyBase64), 'AES-GCM', false, ['decrypt'])
  return openBytes(key, blob, 'connectify/v1/file')
}
