/** The daily clean-up. Each half runs even if the other fails. */

import { logError, type Deps } from './app.ts'

/** Supabase takes up to 1000 paths per call. */
const BATCH = 500

export async function purge(deps: Deps): Promise<void> {
  try {
    const { deletePaths } = await deps.db.call<{ deletePaths: string[] }>('cx_purge', {})
    for (let i = 0; i < deletePaths.length; i += BATCH) await deps.storage.remove(deletePaths.slice(i, i + BATCH))
  } catch (error) {
    logError(deps, 'cron.purge', error)
  }
  try {
    // The copies of reported files can be opened by whoever has the bucket: their rows go only after
    // the files do, so a failure is tried again the next day. At most ten batches a day.
    for (let round = 0; round < 10; round += 1) {
      const { files } = await deps.db.call<{ files: Array<{ id: string; path: string }> }>('cx_purge_moderation', {})
      if (files.length === 0) return
      await deps.storage.remove(files.map((file) => file.path))
      await deps.db.call('cx_report_media_gone', { p_ids: files.map((file) => file.id) })
    }
  } catch (error) {
    logError(deps, 'cron.purge_moderation', error)
  }
}
