import { defineConfig } from 'vitest/config'

export default defineConfig({
  test: {
    environment: 'node',
    include: ['test/**/*.test.ts'],
    testTimeout: 60_000,
    hookTimeout: 60_000,
    // The emulator suites share one Firestore emulator and clear it between
    // tests, so files run one after another.
    fileParallelism: false,
  },
})
