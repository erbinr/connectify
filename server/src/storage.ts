/** The private bucket. Photos and voice notes arrive already encrypted; this only moves bytes. */

import { HttpError } from './errors.ts'

export interface Storage {
  put(path: string, bytes: Uint8Array, contentType: string): Promise<void>
  /** Null when the file is not there. */
  get(path: string): Promise<{ body: ReadableStream<Uint8Array> | Uint8Array; size: number | null } | null>
  remove(paths: string[]): Promise<void>
}

export const BUCKET = 'media'

export class SupabaseStorage implements Storage {
  private readonly base: string
  private readonly key: string
  private readonly fetcher: typeof fetch

  constructor(url: string, serviceKey: string, fetcher: typeof fetch = fetch) {
    this.base = `${url.replace(/\/+$/, '')}/storage/v1`
    this.key = serviceKey
    this.fetcher = fetcher
  }

  private headers(extra: Record<string, string> = {}) {
    return { apikey: this.key, authorization: `Bearer ${this.key}`, ...extra }
  }

  async put(path: string, bytes: Uint8Array, contentType: string): Promise<void> {
    const response = await this.fetcher(`${this.base}/object/${BUCKET}/${path}`, {
      method: 'POST',
      headers: this.headers({ 'content-type': contentType, 'cache-control': 'private, max-age=31536000' }),
      body: bytes,
      signal: AbortSignal.timeout(60_000),
    })
    if (!response.ok) {
      const detail = (await response.text().catch(() => '')).slice(0, 300)
      throw new HttpError(502, 'No hemos podido guardar el archivo.', { point: 'storage.put', upstream: 'supabase-storage', context: { status: response.status, detail } })
    }
    await response.body?.cancel()
  }

  async get(path: string) {
    const response = await this.fetcher(`${this.base}/object/${BUCKET}/${path}`, { headers: this.headers(), signal: AbortSignal.timeout(60_000) })
    if (response.status === 404 || response.status === 400) {
      await response.body?.cancel()
      return null
    }
    if (!response.ok || !response.body) {
      throw new HttpError(502, 'No hemos podido leer el archivo.', { point: 'storage.get', upstream: 'supabase-storage', context: { status: response.status } })
    }
    const length = Number(response.headers.get('content-length'))
    return { body: response.body as ReadableStream<Uint8Array>, size: Number.isFinite(length) && length > 0 ? length : null }
  }

  async remove(paths: string[]): Promise<void> {
    if (paths.length === 0) return
    const response = await this.fetcher(`${this.base}/object/${BUCKET}`, {
      method: 'DELETE',
      headers: this.headers({ 'content-type': 'application/json' }),
      body: JSON.stringify({ prefixes: paths }),
      signal: AbortSignal.timeout(30_000),
    })
    if (!response.ok) {
      throw new HttpError(502, 'No hemos podido borrar el archivo.', { point: 'storage.remove', upstream: 'supabase-storage', context: { status: response.status, count: paths.length } })
    }
    await response.body?.cancel()
  }
}

/** For tests and a laptop. */
export class MemoryStorage implements Storage {
  readonly files = new Map<string, Uint8Array>()

  async put(path: string, bytes: Uint8Array): Promise<void> {
    this.files.set(path, bytes)
  }

  async get(path: string) {
    const bytes = this.files.get(path)
    return bytes ? { body: bytes, size: bytes.length } : null
  }

  async remove(paths: string[]): Promise<void> {
    for (const path of paths) this.files.delete(path)
  }
}
