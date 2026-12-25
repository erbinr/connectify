/** Where calls connect through. Video and audio go from phone to phone; the relay only carries them when a network blocks that, and never records. */

import type { AppEnv } from './env.ts'

export type IceServer = { urls: string[]; username?: string; credential?: string }

/** Finds each phone's own address. Free, and it never carries the call. */
const STUN: IceServer = { urls: ['stun:stun.cloudflare.com:3478'] }
/** A little longer than the longest call. */
const TURN_TTL_SECONDS = 4 * 60 * 60
const TURN_TIMEOUT_MS = 5000

/** Credentials that expire on their own. Without the relay a call still connects on most networks, so a failure is reported, not thrown. */
export async function iceServers(env: AppEnv, report: (error: unknown) => void, fetcher: typeof fetch = fetch): Promise<IceServer[]> {
  const keyId = env.TURN_KEY_ID?.trim()
  const secret = env.TURN_KEY_API_TOKEN?.trim()
  if (!keyId || !secret) {
    const missing = [keyId ? null : 'TURN_KEY_ID', secret ? null : 'TURN_KEY_API_TOKEN'].filter((name) => name !== null)
    // Only production has a database to connect to: there, a missing key deserves a line in the log.
    if (env.SUPABASE_URL) report(new Error(`Falta ${missing.join(' y ')} en el Worker. Las llamadas solo conectan de forma directa.`))
    return [STUN]
  }
  try {
    const response = await fetcher(`https://rtc.live.cloudflare.com/v1/turn/keys/${encodeURIComponent(keyId)}/credentials/generate-ice-servers`, {
      method: 'POST',
      headers: { authorization: `Bearer ${secret}`, 'content-type': 'application/json' },
      body: JSON.stringify({ ttl: TURN_TTL_SECONDS }),
      signal: AbortSignal.timeout(TURN_TIMEOUT_MS),
    })
    if (!response.ok) throw new Error(`Cloudflare TURN respondió ${response.status}`)
    const body = (await response.json()) as { iceServers?: Array<{ urls?: string | string[]; username?: string; credential?: string }> }
    const servers = (body.iceServers ?? []).flatMap(({ urls, username, credential }): IceServer[] =>
      urls ? [{ urls: typeof urls === 'string' ? [urls] : urls, ...(username && credential ? { username, credential } : {}) }] : [],
    )
    if (servers.length === 0) throw new Error('Cloudflare TURN no devolvió servidores')
    return servers
  } catch (error) {
    report(error)
    return [STUN]
  }
}
