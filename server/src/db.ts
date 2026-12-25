/**
 * The database, as the Worker sees it: one function call per request.
 *
 * In production it is PostgREST (/rest/v1/rpc) with the service key. In tests and
 * on a laptop it is PGlite, a Postgres that runs inside Node, loaded with the same
 * migrations. The rules live in the SQL functions, so both run the same code.
 */

import { HttpError } from './errors.ts'

export type Json = null | boolean | number | string | Json[] | { [key: string]: Json }

export interface Db {
  /** Calls public.<fn>(args) and answers its jsonb. A rule broken in SQL arrives as a CodeError. */
  call<T = Record<string, Json>>(fn: string, args: Record<string, unknown>): Promise<T>
}

/** A rule the database refused, by its short code ("not_found", "forbidden"...). */
export class CodeError extends Error {
  readonly code: string
  constructor(code: string) {
    super(code)
    this.name = 'CodeError'
    this.code = code
  }
}

/** SQLSTATE the functions raise with (cx_fail). Anything else is a real failure. */
export const RULE_STATE = 'CX000'

export class RestDb implements Db {
  private readonly url: string
  private readonly key: string
  private readonly fetcher: typeof fetch

  constructor(url: string, serviceKey: string, fetcher: typeof fetch = fetch) {
    this.url = url.replace(/\/+$/, '')
    this.key = serviceKey
    this.fetcher = fetcher
  }

  async call<T>(fn: string, args: Record<string, unknown>): Promise<T> {
    let response: Response
    try {
      response = await this.fetcher(`${this.url}/rest/v1/rpc/${fn}`, {
        method: 'POST',
        headers: { apikey: this.key, authorization: `Bearer ${this.key}`, 'content-type': 'application/json' },
        body: JSON.stringify(args),
        signal: AbortSignal.timeout(15_000),
      })
    } catch (error) {
      throw new HttpError(503, 'No hemos podido conectar con la base de datos.', { point: `db.${fn}`, upstream: 'supabase', cause: error })
    }
    if (response.ok) {
      const text = await response.text()
      return (text ? JSON.parse(text) : null) as T
    }
    const body = (await response.json().catch(() => null)) as { code?: unknown; message?: unknown } | null
    if (body?.code === RULE_STATE && typeof body.message === 'string') throw new CodeError(body.message)
    throw new HttpError(502, 'La base de datos ha respondido con un error.', {
      point: `db.${fn}`,
      upstream: 'supabase',
      context: { status: response.status, code: typeof body?.code === 'string' ? body.code : null, message: typeof body?.message === 'string' ? body.message.slice(0, 300) : null },
    })
  }
}
