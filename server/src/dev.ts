/**
 * The API on a laptop: `npm run dev`. A Postgres inside Node (PGlite) with the
 * real migrations, files in memory, and /v1/auth/dev to sign in without Apple or
 * Google. Nothing is kept when it stops.
 */

import { serve } from '@hono/node-server'
import { createApp, type Deps } from './app.ts'
import { MemoryLive } from './live.ts'
import { MemoryStorage } from './storage.ts'
import { LocalDb } from '../tests/db.ts'

const db = await LocalDb.create()
const deps: Deps = {
  db,
  storage: new MemoryStorage(),
  live: new MemoryLive(),
  env: { DEV_LOGIN: '1', CONTACT_EMAIL: process.env.CONTACT_EMAIL },
  defer: (work) => void work.catch((error) => console.error(error)),
}
const port = Number(process.env.PORT ?? 8787)
serve({ fetch: createApp(() => deps).fetch, port, hostname: '127.0.0.1' })
console.log(`Connectify API en http://127.0.0.1:${port} (datos en memoria)`)
