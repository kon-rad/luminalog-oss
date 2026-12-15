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

/** What the screen shows for this account. `hidden` renders nothing that names the feature. */
export type Availability =
  | { state: 'hidden' }
  /** On Firestore and allowed to migrate. `migrationState` is the server's view of an unfinished run. */
  | { state: 'available'; migrationState: string; decidedBy: 'account' | 'probe' }
  /** Already on its vault, and this browser holds the run that moved it. A roll back may still be possible. */
  | { state: 'switched'; decidedBy: 'probe' }

/**
 * Decide from `GET /v1/vault/account` whether the screen is shown.
 *
 * For an account on Firestore the answer may carry `migrationAllowed` (an
 * additive boolean, true only while the account is on Firestore and on the
 * allow-list). When it does, it decides. When it does not, the allow-list is
 * asked through `probeAllowed`, which changes nothing on the server.
 *
 * An account already on its vault has nothing to migrate and the screen stays
 * hidden, with one exception: the browser that ran the migration still holds
 * the run (`heldRun`), and until the first vault write it can roll back. For
 * that case the allow-list is probed. Any failure hides the screen.
 */
export async function checkAvailability(
  getAccount: () => Promise<unknown>,
  api: MigrationApi,
  heldRun = false,
  newId: () => string = () => crypto.randomUUID(),
): Promise<Availability> {
  let account: unknown
  try {
    account = await getAccount()
  } catch {
    return { state: 'hidden' }
  }
  if (!account || typeof account !== 'object' || Array.isArray(account)) return { state: 'hidden' }
  const fields = account as Record<string, unknown>
  if (fields.backend === 'vault') {
    if (!heldRun || !(await probeAllowed(api, newId))) return { state: 'hidden' }
    return { state: 'switched', decidedBy: 'probe' }
  }
  if (fields.backend !== 'firestore') return { state: 'hidden' }
  const flagged = typeof fields.migrationAllowed === 'boolean'
  const allowed = flagged ? fields.migrationAllowed === true : await probeAllowed(api, newId)
  if (!allowed) return { state: 'hidden' }
  return {
    state: 'available',
    migrationState: typeof fields.migrationState === 'string' ? fields.migrationState : 'none',
    decidedBy: flagged ? 'account' : 'probe',
  }
}

/** `GET /api/vault/account` as the signed-in user, unparsed so additive fields are kept. */
export async function fetchAccount(
  getToken: (forceRefresh: boolean) => Promise<string>,
  doFetch: typeof fetch = (input, init) => fetch(input, init),
  path = '/api/vault/account',
): Promise<unknown> {
  const send = async (forceRefresh: boolean): Promise<Response> =>
    doFetch(path, { headers: { authorization: `Bearer ${await getToken(forceRefresh)}` }, cache: 'no-store' })
  let res = await send(false)
  if (res.status === 401) res = await send(true)
  if (!res.ok) throw new Error(`account: ${res.status}`)
  return res.json()
}

/**
 * A failure in plain words. `detail` is the technical text it was read from,
 * shown small under the sentence so nothing is hidden.
 */
export interface PlainFailure {
  reason: string
  detail: string | null
}

const FAILURES: [RegExp, string][] = [
  [/migration_not_allowed/, 'Migration is not available for this account.'],
  [/vault_unavailable/, 'The server has no journal database configured, or cannot reach it. Nothing was changed.'],
  [/fence_unavailable/, 'The server could not stop older app versions from saving, so nothing was switched. Try again later.'],
  [/reconcile_required/, 'This account has already saved to its vault. Going back now would lose those changes, so it needs a manual reconcile.'],
  [/client_update_required/, 'This version of the web app is too old to write to the vault. Reload the page and try again.'],
  [/writes_paused/, 'Saving is paused for this account on the server. Another migration step may be in progress. Try again in a minute.'],
  [/migration_counts/, 'The server compared the Firestore and vault counts and they do not match, so it refused the switch.'],
  [/predecessor_mismatch|stale_generation/, 'The vault and the server disagree about the latest revision. Press Migrate again: the run continues and brings them level.'],
  [/invalid_state|MigrationStateError|migration_state/, 'The server refused this step because the run is in a different state. Press Migrate again to continue the run.'],
  [/did not expose an ETag/, 'Storage answered, but hid the ETag header. The storage bucket must expose ETag to this site (CORS).'],
  [/failed with status 403/, 'Storage refused a request (status 403). The storage bucket must accept signed requests from this site and answer 404 for an object that does not exist.'],
  [/failed with status 5\d\d/, 'Storage had an error. Nothing was lost. Press Migrate again to continue.'],
  [/Failed to fetch|Load failed|NetworkError|network/i, 'A request did not get through. Check the connection and press Migrate again. If it fails every time, the storage bucket may not allow requests from this site (CORS).'],
  [/permission-denied|insufficient permissions/i, 'Firestore refused a read. Sign out, sign in again and retry.'],
  [/signed-in account changed/, 'The signed-in account changed while the run was working. Sign in to the account you are migrating and continue.'],
  [/different ID than the one the API assigned/, 'Storage already holds a vault that does not belong to this run. This needs a manual check before migrating.'],
  [/The vault is at revision \d+ and the catalog at \d+/, 'The vault in storage and the server catalog are at different revisions. This needs a manual check before continuing.'],
]

export function plainFailure(error: unknown): PlainFailure {
  const detail = error instanceof Error ? `${error.name}: ${error.message}` : String(error)
  for (const [pattern, reason] of FAILURES) if (pattern.test(detail)) return { reason, detail }
  return { reason: 'The run stopped on an error that has no plain description yet.', detail }
}
