import { describe, expect, it } from 'vitest'
import { LocalDb } from './db.ts'

describe('migraciones', () => {
  it('se aplican en un Postgres vacío', async () => {
    const db = await LocalDb.create()
    const tables = await db.pg.query<{ n: number }>(`select count(*)::int as n from pg_tables where schemaname = 'public'`)
    expect(tables.rows[0]!.n).toBe(20)
    const open = await db.pg.query<{ n: number }>(`select count(*)::int as n from pg_tables t join pg_class c on c.relname = t.tablename where t.schemaname = 'public' and not (c.relrowsecurity and c.relforcerowsecurity)`)
    expect(open.rows[0]!.n).toBe(0)
    await db.close()
  })
})
