import { createApp, logError, type Deps } from './app.ts'
import { RestDb } from './db.ts'
import type { AppEnv } from './env.ts'
import { InboxLive, MemoryLive } from './live.ts'
import { SupabaseStorage } from './storage.ts'

export { Inbox } from './inbox.ts'

type ExecutionContext = { waitUntil(promise: Promise<unknown>): void }
type HonoContext = Parameters<typeof app.fetch>[2]

function depsFor(env: AppEnv, ctx: ExecutionContext): Deps | null {
  if (!env.SUPABASE_URL || !env.SUPABASE_SERVICE_ROLE_KEY) return null
  return {
    db: new RestDb(env.SUPABASE_URL, env.SUPABASE_SERVICE_ROLE_KEY),
    storage: new SupabaseStorage(env.SUPABASE_URL, env.SUPABASE_SERVICE_ROLE_KEY),
    live: env.INBOX ? new InboxLive(env.INBOX) : new MemoryLive(),
    env,
    defer: (work) => ctx.waitUntil(work),
  }
}

const app = createApp((c) => depsFor(c.env as AppEnv, c.executionCtx as ExecutionContext))

export default {
  fetch(request: Request, env: AppEnv, ctx: ExecutionContext) {
    return app.fetch(request, env, ctx as HonoContext)
  },
  // Once a day: expired sessions, old counters and logs, and files uploaded but never sent.
  scheduled(_controller: unknown, env: AppEnv, ctx: ExecutionContext) {
    const deps = depsFor(env, ctx)
    if (!deps) return
    ctx.waitUntil(
      (async () => {
        try {
          const result = await deps.db.call<{ deletePaths: string[] }>('cx_purge', {})
          // Supabase takes up to 1000 paths per call.
          for (let i = 0; i < result.deletePaths.length; i += 500) await deps.storage.remove(result.deletePaths.slice(i, i + 500))
        } catch (error) {
          logError(deps, 'cron.purge', error)
        }
      })(),
    )
  },
}
