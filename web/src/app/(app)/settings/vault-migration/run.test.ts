import { afterEach, describe, expect, it, vi } from 'vitest'
import {
  countsDetail, getRun, migrationShown, plainRefusal, POLL_MS, postRun, RunRefused, stageIndex, stageRows, STAGES, toBase64,
  type RunView,
} from './run'

afterEach(() => vi.unstubAllGlobals())

const token = async () => 'synthetic-token'
const view = (extra: Partial<RunView> = {}): RunView => ({
  runId: 'r1', state: 'running', stage: 'starting', done: 0, total: 0, error: null, dryRun: false, ...extra,
})

function answer(status: number, body: unknown) {
  const upstream = vi.fn().mockImplementation(async () => Response.json(body, { status }))
  vi.stubGlobal('fetch', upstream)
  return upstream
}

describe('the two calls', () => {
  it('polls every two seconds', () => {
    expect(POLL_MS).toBe(2000)
  })

  it('GET asks the proxy with the token and no body', async () => {
    const upstream = answer(200, view({ stage: 'copying_entries', done: 5, total: 12 }))
    expect(await getRun(token)).toMatchObject({ stage: 'copying_entries', done: 5, total: 12 })
    const [path, init] = upstream.mock.calls[0]!
    expect(path).toBe('/api/vault/migration/run')
    expect(init.method).toBe('GET')
    expect(init.headers).toEqual({ authorization: 'Bearer synthetic-token' })
    expect(init.body).toBeUndefined()
    expect(init.cache).toBe('no-store')
  })

  it('POST carries the key in the body only, and dryRun only for a dry run', async () => {
    const upstream = answer(202, { runId: 'r1', state: 'running' })
    expect(await postRun(token, 'a2V5', false)).toEqual({ runId: 'r1', state: 'running' })
    expect(await postRun(token, 'a2V5', true)).toEqual({ runId: 'r1', state: 'running' })
    const [path, init] = upstream.mock.calls[0]!
    expect(path).toBe('/api/vault/migration/run')
    expect(init.method).toBe('POST')
    expect(JSON.parse(init.body)).toEqual({ dataKey: 'a2V5' })
    expect(JSON.stringify([path, init.headers]).includes('a2V5')).toBe(false)
    expect(JSON.parse(upstream.mock.calls[1]![1].body)).toEqual({ dataKey: 'a2V5', dryRun: true })
  })

  it('reports a refusal by its code and refreshes the token once on 401', async () => {
    answer(403, { error: 'migration_not_allowed' })
    await expect(getRun(token)).rejects.toMatchObject({ name: 'RunRefused', status: 403, code: 'migration_not_allowed' })
    const tokens: boolean[] = []
    const upstream = vi.fn()
      .mockResolvedValueOnce(Response.json({ error: 'expired' }, { status: 401 }))
      .mockResolvedValueOnce(Response.json(view()))
    vi.stubGlobal('fetch', upstream)
    await getRun(async (force) => { tokens.push(force); return 't' })
    expect(tokens).toEqual([false, true])
  })

  it('shows the screen only for an allowed account on Firestore', async () => {
    answer(200, { backend: 'firestore', migrationState: 'none', migrationAllowed: true })
    expect(await migrationShown(token)).toBe(true)
    answer(200, { backend: 'firestore', migrationState: 'none', migrationAllowed: false })
    expect(await migrationShown(token)).toBe(false)
    answer(200, { backend: 'firestore', migrationState: 'none' })
    expect(await migrationShown(token)).toBe(false)
    answer(200, { backend: 'vault', migrationAllowed: true })
    expect(await migrationShown(token)).toBe(false)
    answer(503, { error: 'vault_unavailable' })
    expect(await migrationShown(token)).toBe(false)
  })

  it('encodes key bytes as standard base64', () => {
    expect(toBase64(new Uint8Array(32).fill(255))).toBe('//////////////////////////////////////////8=')
    expect(toBase64(new Uint8Array(32))).toHaveLength(44)
  })

  it('words refusals plainly', () => {
    expect(plainRefusal(new RunRefused(400, 'data_key_rejected'))).toMatch(/does not open this account/)
    expect(plainRefusal(new RunRefused(503, 'migration_busy'))).toMatch(/Another account/)
    expect(plainRefusal(new RunRefused(500, 'internal_error'))).toMatch(/refused the request/)
    expect(plainRefusal(new TypeError('Failed to fetch'))).toMatch(/did not get through/)
  })
})

describe('stage rows', () => {
  it('lists every stage of the contract once', () => {
    expect(STAGES.map(([id]) => id).sort()).toEqual([
      'copying_changes', 'copying_conversations', 'copying_entries', 'copying_memories', 'copying_messages',
      'copying_profile', 'copying_reports', 'fencing', 'starting', 'switching', 'verifying',
    ])
  })

  it('words the counts of the current stage', () => {
    expect(countsDetail(view({ stage: 'copying_entries', done: 120, total: 412 }))).toBe('120 of 412 entries')
    expect(countsDetail(view({ stage: 'copying_messages', done: 3210, total: 0 }))).toBe('3,210 messages')
    expect(countsDetail(view({ stage: 'fencing' }))).toBeNull()
  })

  it('marks earlier stages done, the current one active and the rest pending', () => {
    const rows = stageRows(view({ stage: 'copying_entries', done: 5, total: 12 }), stageIndex('copying_entries'))
    expect(rows.map((r) => r.state)).toEqual([
      'done', 'done', 'active', 'pending', 'pending', 'pending', 'pending', 'pending', 'pending', 'pending', 'pending',
    ])
    expect(rows[2]!.detail).toBe('5 of 12 entries')
  })

  it('keeps the fence and the delta done while the copy is verified the second time', () => {
    const rows = stageRows(view({ stage: 'verifying' }), stageIndex('copying_changes'))
    const byId = Object.fromEntries(rows.map((r) => [r.id, r.state]))
    expect(byId).toMatchObject({ verifying: 'active', fencing: 'done', copying_changes: 'done', switching: 'pending' })
  })

  it('shows where a run paused or stopped, and a finished run as all done', () => {
    expect(stageRows(view({ state: 'interrupted', stage: 'copying_conversations' }), 0)[3]!.state).toBe('paused')
    expect(stageRows(view({ state: 'failed', stage: 'verifying' }), 0)[7]!.state).toBe('failed')
    expect(stageRows(view({ state: 'done', stage: 'switching' }), 0).every((r) => r.state === 'done')).toBe(true)
  })

  it('a dry run ends at the verification', () => {
    const rows = stageRows(view({ dryRun: true, stage: 'verifying', done: 3 }), 7)
    expect(rows.at(-1)!.id).toBe('verifying')
    expect(rows.at(-1)!.detail).toBe('3 media files checked')
  })
})
