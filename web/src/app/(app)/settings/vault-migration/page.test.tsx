// @vitest-environment jsdom
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

const mocks = vi.hoisted(() => ({ dek: {} as object | null, user: { uid: 'owner', getIdToken: async () => 'synthetic-token' } }))
vi.mock('@/lib/auth-context', () => ({ useAuth: () => ({ user: mocks.user }) }))
vi.mock('@/lib/firebase', () => ({ db: {}, auth: {} }))
vi.mock('@/lib/crypto/dek', () => ({ getCachedDEK: () => mocks.dek }))
vi.mock('firebase/firestore', () => ({
  collection: vi.fn(), doc: vi.fn(), documentId: vi.fn(), getCountFromServer: vi.fn(), getDocFromServer: vi.fn(),
  getDocsFromServer: vi.fn(), limit: vi.fn(), orderBy: vi.fn(), query: vi.fn(), startAfter: vi.fn(), where: vi.fn(),
  Timestamp: { fromMillis: vi.fn() },
}))
vi.mock('@/lib/vault/storage/sessionStore', () => ({
  createSessionVaultStore: () => ({ dispose: vi.fn(), get: vi.fn(), put: vi.fn(), head: vi.fn(), list: vi.fn() }),
}))
import VaultMigrationPage from './page'

interface Call { path: string; method: string; body: Record<string, unknown> | null }
let calls: Call[]

/** The two routes the screen talks to before a run, answered as the API does. */
function api(account: Record<string, unknown>, migration: (body: Record<string, unknown>) => [number, Record<string, unknown>]) {
  vi.stubGlobal('fetch', async (input: string, init?: RequestInit) => {
    const body = init?.body ? (JSON.parse(String(init.body)) as Record<string, unknown>) : null
    calls.push({ path: input, method: init?.method ?? 'GET', body })
    if (input === '/api/vault/account') return Response.json(account)
    if (input === '/api/vault/migration') {
      const [status, answer] = migration(body ?? {})
      return Response.json(answer, { status })
    }
    return Response.json({ error: 'unexpected' }, { status: 500 })
  })
}
const refused: [number, Record<string, unknown>] = [403, { error: 'migration_not_allowed' }]

beforeEach(() => { calls = []; mocks.dek = {}; window.localStorage.clear() })
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

it('shows nothing for an account the API does not allow', async () => {
  api({ backend: 'firestore', migrationState: 'none', migrationAllowed: false }, () => refused)
  render(<VaultMigrationPage />)
  await waitFor(() => expect(screen.getByText('Page not found.')).toBeTruthy())
  expect(screen.queryByText('Vault migration')).toBeNull()
  expect(screen.queryAllByRole('button')).toEqual([])
  expect(calls.map((c) => c.path)).toEqual(['/api/vault/account'])
})

it('shows nothing when the account answer has no flag and the allow-list refuses the probe', async () => {
  api({ backend: 'firestore', migrationState: 'none' }, () => refused)
  render(<VaultMigrationPage />)
  await waitFor(() => expect(screen.getByText('Page not found.')).toBeTruthy())
  expect(calls.map((c) => [c.path, c.body?.action ?? null])).toEqual([['/api/vault/account', null], ['/api/vault/migration', 'checkpoint']])
})

it('shows the Migrate button for an allowed account on Firestore', async () => {
  api({ backend: 'firestore', migrationState: 'none', migrationAllowed: true }, () => refused)
  render(<VaultMigrationPage />)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Migrate' })).toBeTruthy())
  expect(screen.getByRole('button', { name: /^Dry run/ })).toBeTruthy()
  // The flag decided: the allow-list was not probed.
  expect(calls.map((c) => c.path)).toEqual(['/api/vault/account'])
})

it('uses the probe when the account answer has no flag', async () => {
  api({ backend: 'firestore', migrationState: 'none' }, () => [404, { error: 'migration_run_not_found' }])
  render(<VaultMigrationPage />)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Migrate' })).toBeTruthy())
})

it('says migration is not available when start answers 403, and forgets the run', async () => {
  // The probe passes (404 for an unknown run), then `start` is refused.
  api({ backend: 'firestore', migrationState: 'none' }, (body) =>
    body.action === 'start' ? refused : [404, { error: 'migration_run_not_found' }])
  render(<VaultMigrationPage />)
  fireEvent.click(await screen.findByRole('button', { name: 'Migrate' }))
  await waitFor(() => expect(screen.getByText('Migration is not available for this account. Nothing was changed.')).toBeTruthy())
  expect(screen.queryAllByRole('button')).toEqual([])
  expect(calls.filter((c) => c.body?.action === 'start')).toHaveLength(1)
  expect(Object.keys(window.localStorage).filter((k) => k.includes('.run.'))).toEqual([])
})

it('offers to continue after a reload when this browser holds an unfinished run', async () => {
  window.localStorage.setItem('argo.vaultMigration.run.owner', '0f0e0d0c-1111-4222-8333-444455556666')
  window.localStorage.setItem('argo.vaultMigration.checkpoint.owner', JSON.stringify({
    v: 1, vaultId: 'v', phase: 'copy', revision: 3, reads: 90,
    source: { entry: 40, conversation: 2, message: 30, report: 4, memory: 5, state: 1, profile: 1, preferences: 1 },
  }))
  api({ backend: 'firestore', migrationState: 'copying', migrationAllowed: true }, () => refused)
  render(<VaultMigrationPage />)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Continue migration' })).toBeTruthy())
  expect(screen.getAllByRole('listitem').slice(0, 2).map((r) => r.getAttribute('data-state'))).toEqual(['done', 'paused'])
  expect(screen.getByText(/40 entries, 2 conversations, 30 messages, 4 reports, 5 memories copied\. Vault revision 3\./)).toBeTruthy()
})

it('shows nothing for an account that is already on its vault', async () => {
  api({ backend: 'vault', migrationState: 'switched', migrationAllowed: false }, () => [404, { error: 'migration_run_not_found' }])
  render(<VaultMigrationPage />)
  await waitFor(() => expect(screen.getByText('Page not found.')).toBeTruthy())
  expect(calls.map((c) => c.path)).toEqual(['/api/vault/account'])
})

it('keeps roll back within reach in the browser that ran the migration', async () => {
  window.localStorage.setItem('argo.vaultMigration.run.owner', '0f0e0d0c-1111-4222-8333-444455556666')
  api({ backend: 'vault', migrationState: 'switched', migrationAllowed: false }, () => [404, { error: 'migration_run_not_found' }])
  render(<VaultMigrationPage />)
  await waitFor(() => expect(screen.getByText('This account is on its vault. There is nothing to migrate.')).toBeTruthy())
  expect(screen.queryByRole('button', { name: 'Migrate' })).toBeNull()
  expect(screen.getByRole('button', { name: 'Roll back' })).toBeTruthy()
})

it('asks for the recovery code when the journal is locked', async () => {
  mocks.dek = null
  api({ backend: 'firestore', migrationState: 'none', migrationAllowed: true }, () => refused)
  render(<VaultMigrationPage />)
  await waitFor(() => expect(screen.getByText(/Unlock your journal/)).toBeTruthy())
  expect(screen.queryAllByRole('button')).toEqual([])
})
