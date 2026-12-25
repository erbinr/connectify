import { defineConfig } from 'vitest/config'

export default defineConfig({
  test: {
    include: ['tests/**/*.test.ts'],
    // Each file starts its own Postgres in memory: slow to boot when several run at once.
    testTimeout: 30_000,
    hookTimeout: 60_000,
  },
})
