// What the migration screen keeps on this device: the ID of the run, a device
// ID for the API, and the migrator's checkpoint. All of it is IDs, counts and
// reasons. No journal text and no key is stored here.

import {
  MigrationApiError,
  type CheckpointStore,
  type MigrationApi,
  type MigrationCheckpoint,
} from '../../../../../../packages/argo-vault-migrate/src/index.ts'

export type KeyValue = Pick<Storage, 'getItem' | 'setItem' | 'removeItem'>

const PREFIX = 'argo.vaultMigration'
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

const runKey = (uid: string): string => `${PREFIX}.run.${uid}`
const checkpointKey = (uid: string): string => `${PREFIX}.checkpoint.${uid}`
const DEVICE_KEY = `${PREFIX}.deviceId`

/** The run this device started for the account, or null. */
export function loadRunId(storage: KeyValue, uid: string): string | null {
  const held = storage.getItem(runKey(uid))
  return held && UUID.test(held) ? held : null
}

/** The stored run, or a new one that is stored before it is used. */
export function ensureRunId(storage: KeyValue, uid: string, newId: () => string = () => crypto.randomUUID()): string {
  const held = loadRunId(storage, uid)
  if (held) return held
  const created = newId()
  storage.setItem(runKey(uid), created)
  return created
}

/** Forget a run that is finished (failed or rolled back), with its checkpoint. */
export function forgetRun(storage: KeyValue, uid: string): void {
  storage.removeItem(runKey(uid))
  storage.removeItem(checkpointKey(uid))
}

export function deviceId(storage: KeyValue, newId: () => string = () => crypto.randomUUID()): string {
  const held = storage.getItem(DEVICE_KEY)
  if (held && UUID.test(held)) return held
  const created = newId()
  storage.setItem(DEVICE_KEY, created)
  return created
}

export function localCheckpointStore(storage: KeyValue): CheckpointStore {
  return {
    async load(uid) {
      const raw = storage.getItem(checkpointKey(uid))
      if (!raw) return null
      try {
        const parsed = JSON.parse(raw) as MigrationCheckpoint
        return parsed && parsed.v === 1 && typeof parsed.vaultId === 'string' ? parsed : null
      } catch {
        return null
      }
    },
    async save(uid, checkpoint) {
      storage.setItem(checkpointKey(uid), JSON.stringify(checkpoint))
    },
    async clear(uid) {
      storage.removeItem(checkpointKey(uid))
    },
  }
}

/**
 * Ask the server whether this account may migrate, without changing anything.
 * The API checks its allow-list before it looks at the request, so a
 * checkpoint for a run that does not exist answers 403 for an account that is
 * not allowed and 404 for one that is.
 */
export async function probeAllowed(api: MigrationApi, newId: () => string = () => crypto.randomUUID()): Promise<boolean> {
  try {
    await api.migration({ action: 'checkpoint', runId: newId(), checkpoint: {} })
    return true
  } catch (err) {
    if (err instanceof MigrationApiError && err.status === 404 && err.code === 'migration_run_not_found') return true
    // Anything else, including 403 and an unreachable API, shows nothing.
    return false
  }
}
