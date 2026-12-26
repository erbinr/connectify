/**
 * Prints: keyed hashes that recognise an email, a sign-in or a network without storing it.
 *
 * Without the Worker's key a print says nothing and cannot be tested against a list
 * of emails or addresses, so a copy of the database alone does not reveal them.
 */

import type { AppEnv } from './env.ts'
import { HttpError } from './errors.ts'

/** Only for a laptop and tests (DEV_LOGIN): there is nothing to protect there. */
const DEV_KEY = Buffer.alloc(32, 7).toString('base64')

async function printKey(env: AppEnv): Promise<CryptoKey> {
  const secret = env.TOKEN_SEAL_KEY ?? (env.DEV_LOGIN === '1' ? DEV_KEY : undefined)
  const raw = Buffer.from(secret ?? '', 'base64')
  // Better nobody signs in than that a mark goes unchecked without anyone noticing.
  if (raw.length !== 32) throw new HttpError(503, 'El servicio no está configurado.', { code: 'not_configured', point: 'prints.key' })
  const base = await crypto.subtle.importKey('raw', raw, 'HKDF', false, ['deriveKey'])
  // Its own key, apart from the one that seals Apple's tokens.
  return crypto.subtle.deriveKey(
    { name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: new TextEncoder().encode('connectify/prints/v1') },
    base, { name: 'HMAC', hash: 'SHA-256', length: 256 }, false, ['sign'],
  )
}

async function print(key: CryptoKey, value: string): Promise<string> {
  return Buffer.from(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(value))).toString('hex')
}

/** One print per way in and one per email, without repeats. */
export async function identityPrints(env: AppEnv, identities: Array<{ provider: string; subject: string; email: string | null }>): Promise<string[]> {
  const values = new Set<string>()
  for (const { provider, subject, email } of identities) {
    values.add(`${provider}:${subject}`)
    if (email) values.add(`email:${email.toLowerCase()}`)
  }
  const key = await printKey(env)
  return Promise.all([...values].map((value) => print(key, value)))
}

/** An IPv4 address, or the /64 of an IPv6 one: a home gets at least that many and could hop inside it. */
export function networkOf(address: string): string {
  if (!address.includes(':')) return address
  const mapped = /^::ffff:(\d+\.\d+\.\d+\.\d+)$/i.exec(address)
  if (mapped) return mapped[1]!
  const [left = '', right] = address.toLowerCase().split('::')
  const start = left ? left.split(':') : []
  const end = right ? right.split(':') : []
  const groups = right === undefined ? start : [...start, ...Array<string>(Math.max(0, 8 - start.length - end.length)).fill('0'), ...end]
  return `${groups.slice(0, 4).map((group) => group.replace(/^0+(?=.)/, '')).join(':')}::/64`
}

/** Changes every day, so that the visits of a network cannot be followed from one day to the next. */
export async function networkPrint(env: AppEnv, address: string, now = new Date()): Promise<string> {
  return print(await printKey(env), `network:${now.toISOString().slice(0, 10)}:${networkOf(address)}`)
}
