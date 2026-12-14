import { defineConfig } from 'vitest/config'
import { fileURLToPath } from 'node:url'

export default defineConfig({
  // Next.js compiles JSX with the automatic runtime, so component files never
  // import React. Vitest transforms them itself and needs to be told the same,
  // otherwise any test that imports a .tsx module fails to parse. Affects tests
  // only; the Next build has its own pipeline.
  oxc: { jsx: { runtime: 'automatic' } },
  resolve: {
    // Mirror the tsconfig `@/*` -> `./src/*` alias so test files can import
    // modules the same way app/component code does.
    // `@argo/vault` is the vault codec in ../packages/argo-vault, imported from
    // source (same mapping as the tsconfig path). Listed first so the `@` prefix
    // alias below does not claim it.
    alias: [
      {
        find: /^@argo\/vault$/,
        replacement: fileURLToPath(new URL('../packages/argo-vault/src/index.ts', import.meta.url)),
      },
      { find: '@', replacement: fileURLToPath(new URL('./src', import.meta.url)) },
    ],
  },
  test: {
    // Node 22 provides a global `crypto.subtle`, matching the browser runtime.
    environment: 'node',
    globals: true,
    setupFiles: ['src/testSetup/noNetwork.ts'],
  },
})
