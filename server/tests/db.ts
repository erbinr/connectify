import { readdirSync, readFileSync } from 'node:fs'
import { PGlite } from '@electric-sql/pglite'
import { CodeError, RULE_STATE, type Db } from '../src/db.ts'

const MIGRATIONS = new URL('../supabase/migrations/', import.meta.url)

export function migrationFiles(): string[] {
  return readdirSync(MIGRATIONS).filter((file) => file.endsWith('.sql')).sort()
}

/** A fresh Postgres in memory with every migration applied, behind the same interface as production. */
export class LocalDb implements Db {
  readonly pg: PGlite
  private constructor(pg: PGlite) {
    this.pg = pg
  }

  static async create(): Promise<LocalDb> {
    const pg = new PGlite()
    for (const file of migrationFiles()) {
      await pg.exec(readFileSync(new URL(file, MIGRATIONS), 'utf8'))
    }
    return new LocalDb(pg)
  }

  async call<T>(fn: string, args: Record<string, unknown>): Promise<T> {
    if (!/^cx_[a-z_]+$/.test(fn)) throw new Error(`Función no válida: ${fn}`)
    const names = Object.keys(args)
    const list = names.map((name, i) => `${name} => $${i + 1}`).join(', ')
    try {
      const result = await this.pg.query<{ result: T }>(
        `select public.${fn}(${list}) as result`,
        names.map((name) => encode(args[name])),
      )
      return result.rows[0]!.result
    } catch (error) {
      const failure = error as { code?: string; message?: string }
      if (failure.code === RULE_STATE && failure.message) throw new CodeError(failure.message)
      throw error
    }
  }

  close(): Promise<void> {
    return this.pg.close()
  }
}

/** PostgREST takes a JSON body and casts by the argument's type. Here the driver needs objects as text. */
function encode(value: unknown): unknown {
  if (value === undefined) return null
  if (value !== null && typeof value === 'object' && !Array.isArray(value)) return JSON.stringify(value)
  if (Array.isArray(value) && value.some((item) => item !== null && typeof item === 'object')) return JSON.stringify(value)
  return value
}
