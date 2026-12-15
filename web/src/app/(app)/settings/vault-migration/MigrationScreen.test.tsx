// @vitest-environment jsdom
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

const mocks = vi.hoisted(() => ({
  slot: null as Uint8Array | null,
  user: { uid: 'owner', getIdToken: async () => 'synthetic-token' },
}))
vi.mock('@/lib/auth-context', () => ({ useAuth: () => ({ user: mocks.user }) }))
vi.mock('@/lib/crypto/keys/browserSlot', () => ({ loadSlot: async () => mocks.slot }))
import MigrationScreen from './MigrationScreen'
import VaultMigrationPage from './page'
import { MAX_RESUMES, type RunView } from './run'

interface Call { path: string; method: string; body: Record<string, unknown> | null }
let calls: Call[]

const view = (extra: Partial<RunView> = {}): RunView => ({
  runId: 'r1', state: 'running', stage: 'starting', done: 0, total: 0, error: null, dryRun: false, ...extra,
})
const idle = view({ runId: null, state: 'idle' })
const KEY = '//////////////////////////////////////////8='

/** The three routes the screen talks to, answered from queues: the last answer of a queue repeats. */
function api(account: Record<string, unknown>, gets: RunView[], posts: [number, Record<string, unknown>][] = [[202, { runId: 'r1', state: 'running' }]]) {
  const nextGet = [...gets]
  const nextPost = [...posts]
  vi.stubGlobal('fetch', async (input: string, init?: RequestInit) => {
    const method = init?.method ?? 'GET'
    calls.push({ path: input, method, body: init?.body ? (JSON.parse(String(init.body)) as Record<string, unknown>) : null })
    if (input === '/api/vault/account') return Response.json(account)
    if (input === '/api/vault/migration/run' && method === 'GET') {
      return Response.json(nextGet.length > 1 ? nextGet.shift() : nextGet[0])
    }
    if (input === '/api/vault/migration/run' && method === 'POST') {
      const [status, body] = nextPost.length > 1 ? nextPost.shift()! : nextPost[0]!
      return Response.json(body, { status })
    }
    return Response.json({ error: 'unexpected' }, { status: 500 })
  })
}
const allowed = { backend: 'firestore', migrationState: 'none', migrationAllowed: true }
const posts = () => calls.filter((c) => c.method === 'POST')

beforeEach(() => { calls = []; mocks.slot = new Uint8Array(32).fill(255) })
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

it('shows nothing unless the account answer says migration is allowed', async () => {
  for (const account of [
    { backend: 'firestore', migrationState: 'none', migrationAllowed: false },
    { backend: 'firestore', migrationState: 'none' },
    { backend: 'vault', migrationAllowed: true },
  ]) {
    calls = []
    api(account, [idle])
    render(<MigrationScreen pollMs={5} />)
    await waitFor(() => expect(screen.getByText('Page not found.')).toBeTruthy())
    expect(screen.queryByText('Vault migration')).toBeNull()
    expect(screen.queryAllByRole('button')).toEqual([])
    // Nothing but the account was asked for: no run route, no probe.
    expect(calls.map((c) => c.path)).toEqual(['/api/vault/account'])
    cleanup()
  }
})

it('the page renders the screen', async () => {
  api(allowed, [idle])
  render(<VaultMigrationPage />)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Migrate' })).toBeTruthy())
  expect(screen.getByRole('button', { name: /^Dry run/ })).toBeTruthy()
})

it('Migrate sends the key once, then shows the stages the server reports until the account is on its vault', async () => {
  api(allowed, [
    idle,
    view({ stage: 'copying_entries', done: 5, total: 12 }),
    view({ stage: 'copying_messages', done: 30 }),
    view({ stage: 'verifying' }),
    view({ state: 'done', stage: 'switching' }),
  ])
  render(<MigrationScreen pollMs={5} />)
  fireEvent.click(await screen.findByRole('button', { name: 'Migrate' }))
  await waitFor(() => expect(screen.getByText(/This account is on its vault/)).toBeTruthy())
  expect(posts()).toHaveLength(1)
  expect(posts()[0]!.body).toEqual({ dataKey: KEY })
  // The key bytes read from this browser were zeroed after encoding.
  expect([...mocks.slot!].every((b) => b === 0)).toBe(true)
  expect(calls.filter((c) => c.method === 'GET' && c.path.endsWith('/run')).length).toBeGreaterThanOrEqual(4)
  expect(screen.queryAllByRole('button')).toEqual([])
})

it('shows counts for the stage in progress', async () => {
  api(allowed, [view({ stage: 'copying_entries', done: 5, total: 12 })])
  render(<MigrationScreen pollMs={5} />)
  await waitFor(() => expect(screen.getByText('5 of 12 entries')).toBeTruthy())
  // A run that was already working is shown without a new request to start it.
  expect(posts()).toEqual([])
  expect(screen.getByRole('button', { name: 'Migrating' }).hasAttribute('disabled')).toBe(true)
})

it('sends the run again by itself when the server reports it interrupted', async () => {
  api(allowed, [
    view({ state: 'interrupted', stage: 'copying_conversations', done: 2 }),
    view({ stage: 'copying_conversations', done: 3, total: 3 }),
    view({ state: 'done', stage: 'switching' }),
  ])
  render(<MigrationScreen pollMs={5} />)
  await waitFor(() => expect(screen.getByText(/This account is on its vault/)).toBeTruthy())
  expect(posts()).toHaveLength(1)
  expect(posts()[0]!.body).toEqual({ dataKey: KEY })
})

it('stops sending an interrupted run again after a few tries', async () => {
  api(allowed, [view({ state: 'interrupted', stage: 'copying_entries' })], [[202, { runId: 'r1', state: 'interrupted' }]])
  render(<MigrationScreen pollMs={2} />)
  await waitFor(() => expect(posts()).toHaveLength(MAX_RESUMES))
  await new Promise((r) => setTimeout(r, 60))
  expect(posts()).toHaveLength(MAX_RESUMES)
  await waitFor(() => expect(screen.getByRole('button', { name: 'Migrate' }).hasAttribute('disabled')).toBe(false))
})

it('the dry run button sends dryRun and reports a clean end', async () => {
  api(allowed, [idle, view({ dryRun: true, stage: 'verifying', done: 2 }), view({ dryRun: true, state: 'done', stage: 'verifying' })])
  render(<MigrationScreen pollMs={5} />)
  fireEvent.click(await screen.findByRole('button', { name: /^Dry run/ }))
  await waitFor(() => expect(screen.getByText(/Dry run finished. Nothing was written/)).toBeTruthy())
  expect(posts().map((c) => c.body)).toEqual([{ dataKey: KEY, dryRun: true }])
  // Still on Firestore: the Migrate button is there for the real run.
  expect(screen.getByRole('button', { name: 'Migrate' }).hasAttribute('disabled')).toBe(false)
})

it('shows the failure reason the server gives', async () => {
  api(allowed, [idle, view({ state: 'failed', stage: 'verifying', error: 'Some media files of this account are missing from storage. The account was not switched and can still be used as before.' })])
  render(<MigrationScreen pollMs={5} />)
  fireEvent.click(await screen.findByRole('button', { name: 'Migrate' }))
  await waitFor(() => expect(screen.getByRole('alert').textContent).toMatch(/media files of this account are missing/))
  expect(screen.getByRole('button', { name: 'Migrate' }).hasAttribute('disabled')).toBe(false)
})

it('words a refused start plainly', async () => {
  api(allowed, [idle], [[400, { error: 'data_key_rejected' }]])
  render(<MigrationScreen pollMs={5} />)
  fireEvent.click(await screen.findByRole('button', { name: 'Migrate' }))
  await waitFor(() => expect(screen.getByRole('alert').textContent).toMatch(/does not open this account/))
})

it('hides itself when the server refuses the account at the start', async () => {
  api(allowed, [idle], [[403, { error: 'migration_not_allowed' }]])
  render(<MigrationScreen pollMs={5} />)
  fireEvent.click(await screen.findByRole('button', { name: 'Migrate' }))
  await waitFor(() => expect(screen.getByText('Page not found.')).toBeTruthy())
})

it('asks to unlock first when this browser holds no key, and sends nothing', async () => {
  mocks.slot = null
  api(allowed, [idle])
  render(<MigrationScreen pollMs={5} />)
  fireEvent.click(await screen.findByRole('button', { name: 'Migrate' }))
  await waitFor(() => expect(screen.getByRole('alert').textContent).toMatch(/does not hold the journal key/))
  expect(posts()).toEqual([])
})
