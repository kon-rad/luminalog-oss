import { describe, expect, it, vi } from 'vitest'
import { MigrationApiError, type MigrationApi, type MigrationCheckpoint } from '../../../../../../packages/argo-vault-migrate/src/index.ts'
import {
  checkAvailability,
  deviceId,
  ensureRunId,
  fetchAccount,
  forgetRun,
  loadRunId,
  localCheckpointStore,
  plainFailure,
  probeAllowed,
  type KeyValue,
} from './local'

function memoryStorage(): KeyValue & { held: Map<string, string> } {
  const held = new Map<string, string>()
  return {
    held,
    getItem: (key) => held.get(key) ?? null,
    setItem: (key, value) => void held.set(key, value),
    removeItem: (key) => void held.delete(key),
  }
}

const RUN = '0f0e0d0c-1111-4222-8333-444455556666'

describe('migration screen local state', () => {
  it('keeps one run ID per account until the run is forgotten', () => {
    const storage = memoryStorage()
    expect(loadRunId(storage, 'u1')).toBeNull()
    expect(ensureRunId(storage, 'u1', () => RUN)).toBe(RUN)
    expect(ensureRunId(storage, 'u1', () => 'unused')).toBe(RUN)
    expect(loadRunId(storage, 'u2')).toBeNull()
    forgetRun(storage, 'u1')
    expect(loadRunId(storage, 'u1')).toBeNull()
  })

  it('ignores a stored run ID that is not a UUID', () => {
    const storage = memoryStorage()
    storage.setItem('argo.vaultMigration.run.u1', 'garbage')
    expect(loadRunId(storage, 'u1')).toBeNull()
  })

  it('keeps one device ID', () => {
    const storage = memoryStorage()
    expect(deviceId(storage, () => RUN)).toBe(RUN)
    expect(deviceId(storage, () => 'unused')).toBe(RUN)
  })

  it('stores, loads and clears a checkpoint, and survives a corrupt one', async () => {
    const storage = memoryStorage()
    const store = localCheckpointStore(storage)
    const checkpoint = { v: 1, vaultId: 'v', revision: 3, phase: 'copy' } as unknown as MigrationCheckpoint
    await store.save('u1', checkpoint)
    expect(await store.load('u1')).toEqual(checkpoint)
    expect(await store.load('u2')).toBeNull()
    storage.setItem('argo.vaultMigration.checkpoint.u1', '{not json')
    expect(await store.load('u1')).toBeNull()
    await store.save('u1', checkpoint)
    await store.clear('u1')
    expect(await store.load('u1')).toBeNull()
  })

  it('forgetting a run removes its checkpoint too', async () => {
    const storage = memoryStorage()
    ensureRunId(storage, 'u1', () => RUN)
    await localCheckpointStore(storage).save('u1', { v: 1, vaultId: 'v' } as unknown as MigrationCheckpoint)
    forgetRun(storage, 'u1')
    expect(storage.held.size).toBe(0)
  })
})

describe('allow probe', () => {
  const api = (answer: () => Promise<never> | Promise<unknown>): MigrationApi => ({
    migration: vi.fn(answer) as unknown as MigrationApi['migration'],
    commitRevision: vi.fn() as unknown as MigrationApi['commitRevision'],
  })

  it('is allowed when the API gets as far as looking for the run', async () => {
    const probe = api(() => Promise.reject(new MigrationApiError(404, 'migration_run_not_found')))
    expect(await probeAllowed(probe, () => RUN)).toBe(true)
    expect(probe.migration).toHaveBeenCalledWith({ action: 'checkpoint', runId: RUN, checkpoint: {} })
  })

  it('is not allowed on 403, on any other refusal, and when the API is unreachable', async () => {
    expect(await probeAllowed(api(() => Promise.reject(new MigrationApiError(403, 'migration_not_allowed'))))).toBe(false)
    expect(await probeAllowed(api(() => Promise.reject(new MigrationApiError(404, 'http_404'))))).toBe(false)
    expect(await probeAllowed(api(() => Promise.reject(new MigrationApiError(500, 'http_500'))))).toBe(false)
    expect(await probeAllowed(api(() => Promise.reject(new TypeError('network'))))).toBe(false)
  })

  it('never uses the stored run for the probe', async () => {
    const probe = api(() => Promise.reject(new MigrationApiError(404, 'migration_run_not_found')))
    await probeAllowed(probe)
    const sent = (probe.migration as unknown as ReturnType<typeof vi.fn>).mock.calls[0][0] as { runId: string }
    expect(sent.runId).not.toBe(RUN)
    expect(sent.runId).toMatch(/^[0-9a-f-]{36}$/)
  })
})

describe('availability', () => {
  const api = (answer: () => Promise<unknown>): MigrationApi => ({
    migration: vi.fn(answer) as unknown as MigrationApi['migration'],
    commitRevision: vi.fn() as unknown as MigrationApi['commitRevision'],
  })
  const allowedProbe = () => api(() => Promise.reject(new MigrationApiError(404, 'migration_run_not_found')))
  const refusedProbe = () => api(() => Promise.reject(new MigrationApiError(403, 'migration_not_allowed')))

  it('uses migrationAllowed from the account answer and does not probe', async () => {
    const probe = refusedProbe()
    expect(
      await checkAvailability(async () => ({ backend: 'firestore', migrationState: 'none', migrationAllowed: true }), probe),
    ).toEqual({ state: 'available', migrationState: 'none', decidedBy: 'account' })
    const allowed = allowedProbe()
    expect(
      await checkAvailability(async () => ({ backend: 'firestore', migrationState: 'none', migrationAllowed: false }), allowed),
    ).toEqual({ state: 'hidden' })
    expect(probe.migration).not.toHaveBeenCalled()
    expect(allowed.migration).not.toHaveBeenCalled()
  })

  it('falls back to the probe when the account answer has no migrationAllowed', async () => {
    const account = async () => ({ backend: 'firestore', migrationState: 'copying' })
    expect(await checkAvailability(account, allowedProbe(), false, () => RUN)).toEqual({
      state: 'available', migrationState: 'copying', decidedBy: 'probe',
    })
    expect(await checkAvailability(account, refusedProbe())).toEqual({ state: 'hidden' })
    // No database on the server: the account answers firestore and the probe answers 503.
    const unavailable = api(() => Promise.reject(new MigrationApiError(503, 'vault_unavailable')))
    expect(await checkAvailability(async () => ({ backend: 'firestore', migrationState: 'none' }), unavailable)).toEqual({ state: 'hidden' })
  })

  it('hides an account that is already on its vault, unless this browser holds its run and is still allowed', async () => {
    // The account route answers migrationAllowed false for every account on its vault.
    const vault = async () => ({ backend: 'vault', migrationState: 'switched', migrationAllowed: false })
    const unused = allowedProbe()
    expect(await checkAvailability(vault, unused)).toEqual({ state: 'hidden' })
    expect(unused.migration).not.toHaveBeenCalled()
    expect(await checkAvailability(vault, allowedProbe(), true)).toEqual({ state: 'switched', decidedBy: 'probe' })
    expect(await checkAvailability(vault, refusedProbe(), true)).toEqual({ state: 'hidden' })
    expect(await checkAvailability(async () => ({ backend: 'vault' }), allowedProbe(), true)).toEqual({ state: 'switched', decidedBy: 'probe' })
  })

  it('hides the screen when the account cannot be read or makes no sense', async () => {
    const probe = allowedProbe()
    expect(await checkAvailability(() => Promise.reject(new Error('account: 500')), probe)).toEqual({ state: 'hidden' })
    expect(await checkAvailability(async () => null, probe)).toEqual({ state: 'hidden' })
    expect(await checkAvailability(async () => ({ backend: 'other', migrationAllowed: true }), probe)).toEqual({ state: 'hidden' })
    // A value that is not a boolean is not trusted as the flag: the probe decides.
    expect(await checkAvailability(async () => ({ backend: 'firestore', migrationAllowed: 'yes' }), refusedProbe())).toEqual({ state: 'hidden' })
    expect(probe.migration).not.toHaveBeenCalled()
  })

  it('fetchAccount sends the token, retries once after 401 and keeps additive fields', async () => {
    const calls: { url: string; auth: string }[] = []
    const answers = [new Response('{}', { status: 401 }), Response.json({ backend: 'firestore', migrationAllowed: true, extra: 1 })]
    const doFetch = (async (input: string, init?: RequestInit) => {
      calls.push({ url: input, auth: (init?.headers as Record<string, string>).authorization })
      return answers.shift()!
    }) as unknown as typeof fetch
    const account = await fetchAccount(async (force) => (force ? 'fresh' : 'stale'), doFetch)
    expect(account).toEqual({ backend: 'firestore', migrationAllowed: true, extra: 1 })
    expect(calls).toEqual([
      { url: '/api/vault/account', auth: 'Bearer stale' },
      { url: '/api/vault/account', auth: 'Bearer fresh' },
    ])
    await expect(fetchAccount(async () => 't', (async () => new Response('{}', { status: 503 })) as unknown as typeof fetch)).rejects.toThrow('account: 503')
  })
})

describe('plain failure reasons', () => {
  it('names the cause in plain words and keeps the technical text', () => {
    const cases: [unknown, RegExp][] = [
      [new MigrationApiError(503, 'vault_unavailable'), /no journal database/],
      [new MigrationApiError(403, 'migration_not_allowed'), /not available for this account/],
      [new MigrationApiError(503, 'fence_unavailable'), /could not stop older app versions/],
      [new MigrationApiError(409, 'reconcile_required'), /already saved to its vault/],
      [new MigrationApiError(409, 'migration_counts'), /do not match/],
      [new Error('Storage get of vault/vault.json failed with status 403'), /answer 404 for an object that does not exist/],
      [new Error('Storage did not expose an ETag for vault/current'), /expose ETag/],
      [new TypeError('Failed to fetch'), /did not get through/],
      ['FirebaseError: Missing or insufficient permissions.', /Firestore refused a read/],
    ]
    for (const [error, expected] of cases) {
      const plain = plainFailure(error)
      expect(plain.reason, String(error)).toMatch(expected)
      expect(plain.detail).toBeTruthy()
    }
  })

  it('still shows the technical text for a failure it has no sentence for', () => {
    expect(plainFailure(new Error('something new'))).toEqual({
      reason: 'The run stopped on an error that has no plain description yet.',
      detail: 'Error: something new',
    })
  })
})
