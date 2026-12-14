import { describe, expect, it, vi } from 'vitest'
import { MigrationApiError, type MigrationApi, type MigrationCheckpoint } from '../../../../../../packages/argo-vault-migrate/src/index.ts'
import { deviceId, ensureRunId, forgetRun, loadRunId, localCheckpointStore, probeAllowed, type KeyValue } from './local'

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
