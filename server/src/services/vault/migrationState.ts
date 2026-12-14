import {
  CatalogValidationError,
  MigrationRunNotFoundError,
  MigrationStateError,
  type AccountState,
  type CatalogStore,
  type JsonObject,
  type MigrationRun,
  type StorageKind,
} from './catalogStore'
import { VaultHttpError } from './sync'

// The migration actions behind POST /v1/vault/migration.
//
// Two stores change during a cutover: the catalog (Postgres) and one
// server-owned Firestore field, `users/{uid}.journalStore`. The Firestore rules
// let a client write journal data only while that field is absent or
// "firestore", and no client can set or clear it. There is no transaction across
// the two, so each action orders its two writes so that a crash between them
// leaves the account closed to Firestore writes, never open while the catalog
// believes it is fenced or switched:
//
//   fence, switch: Firestore field first ("vault"), then the catalog, then the
//                  field once more.
//   rollback:      catalog first, then the Firestore field ("firestore").
//
// Every action is idempotent, so the caller repeats it after a crash.
//
// A fence can be left behind: the Firestore field was written and the catalog
// then refused or never ran the fence (the run failed in between, or the process
// died and the migrator gave up). `rollback` and `fail` clear it. They reopen
// Firestore only when the catalog says the account is open: backend firestore,
// writes not paused, and not in the fenced or switched state. An account whose
// catalog backend is vault is never reopened.

export const JOURNAL_STORE_FIELD = 'journalStore'
export type JournalStoreValue = 'firestore' | 'vault'

/** The Firestore side of the fence. Tests pass a fake. */
export interface JournalStoreFence {
  setJournalStore(uid: string, value: JournalStoreValue): Promise<void>
}

/** The part of the Admin Firestore API the fence needs. */
export interface FenceFirestore {
  collection(name: string): {
    doc(id: string): { set(data: Record<string, unknown>, options: { merge: boolean }): Promise<unknown> }
  }
}

export function createFirestoreFence(db: FenceFirestore): JournalStoreFence {
  return {
    async setJournalStore(uid, value) {
      await db.collection('users').doc(uid).set({ [JOURNAL_STORE_FIELD]: value }, { merge: true })
    },
  }
}

/** Parses VAULT_MIGRATION_UIDS: comma separated uids. Unset or empty means nobody. */
export function parseMigrationAllowList(raw: string | undefined): Set<string> {
  return new Set((raw ?? '').split(',').map((s) => s.trim()).filter((s) => s.length > 0))
}

export const MIGRATION_ACTIONS = [
  'start', 'checkpoint', 'counts', 'fence', 'switch', 'rollback', 'fail',
] as const
export type MigrationActionName = (typeof MIGRATION_ACTIONS)[number]

export interface MigrationRequest {
  action: MigrationActionName
  runId: string
  checkpoint?: JsonObject
  counts?: { source: JsonObject; vault: JsonObject }
  storageKind: StorageKind
  error?: string
}

export interface MigrationOutcome {
  account: AccountState
  run: MigrationRun
  reconcileRequired: boolean
}

export function parseMigrationRequest(body: unknown): MigrationRequest {
  if (typeof body !== 'object' || body === null || Array.isArray(body)) {
    throw new CatalogValidationError('body must be a JSON object')
  }
  const b = body as Record<string, any>
  // The plan called the counts action "verify"; both names are accepted.
  const action = b.action === 'verify' ? 'counts' : b.action
  if (!MIGRATION_ACTIONS.includes(action)) {
    throw new CatalogValidationError(`action must be one of ${MIGRATION_ACTIONS.join(', ')}`)
  }
  if (typeof b.runId !== 'string') throw new CatalogValidationError('runId must be a UUID')
  if (b.error !== undefined && typeof b.error !== 'string') {
    throw new CatalogValidationError('error must be a string')
  }
  return {
    action,
    runId: b.runId,
    checkpoint: b.checkpoint,
    counts: b.counts,
    storageKind: b.storageKind ?? 'argo_s3',
    error: b.error,
  }
}

export interface MigrationDeps {
  store: CatalogStore
  fence: JournalStoreFence
  allowList: ReadonlySet<string>
}

async function setFence(fence: JournalStoreFence, uid: string, value: JournalStoreValue): Promise<void> {
  try {
    await fence.setJournalStore(uid, value)
  } catch {
    // The cause is not forwarded: it can name the document path and credentials.
    throw new VaultHttpError(503, 'fence_unavailable')
  }
}

/**
 * Refuses a fence or switch the catalog would refuse anyway, before the Firestore
 * field is written, so a request that cannot succeed never closes an account.
 */
async function requireRunState(
  store: CatalogStore, uid: string, runId: string, action: 'fence' | 'switch', allowed: string[],
): Promise<void> {
  const run = await store.getMigrationRun(uid, runId)
  if (!run) throw new MigrationRunNotFoundError()
  if (!allowed.includes(run.state)) throw new MigrationStateError(run.state, action)
}

/** True when the catalog holds no fence and no vault backend for this account. */
export function catalogIsOpen(account: AccountState | null): boolean {
  return account !== null
    && account.backend === 'firestore'
    && !account.writesPaused
    && account.migrationState !== 'fenced'
    && account.migrationState !== 'switched'
}

/**
 * Clears a Firestore fence the catalog does not back. Reads the account again
 * right before the write, and does nothing unless the catalog is open.
 */
async function reopenIfCatalogOpen(deps: MigrationDeps, uid: string): Promise<AccountState | null> {
  const account = await deps.store.getAccount(uid)
  if (!catalogIsOpen(account)) return account
  return reopen(deps, uid)
}

/**
 * Writes "firestore", then reads the catalog once more and closes Firestore
 * again if a fence landed meanwhile. Together with the confirming write after
 * every fence and switch, this makes the last write "vault" in every
 * interleaving of a reopen with a concurrent fence of another run.
 */
async function reopen(deps: MigrationDeps, uid: string): Promise<AccountState | null> {
  await setFence(deps.fence, uid, 'firestore')
  const after = await deps.store.getAccount(uid)
  if (!catalogIsOpen(after)) await setFence(deps.fence, uid, 'vault')
  return after
}

/**
 * A rollback or fail the catalog refused because the run is already finished.
 * If that run belongs to this user and the catalog is open, the action still
 * clears a leftover Firestore fence and answers with the current state.
 * Otherwise the catalog's refusal stands.
 */
async function clearLeftoverFence(
  deps: MigrationDeps, uid: string, runId: string, refusal: unknown,
): Promise<MigrationOutcome> {
  if (!(refusal instanceof MigrationStateError)) throw refusal
  const run = await deps.store.getMigrationRun(uid, runId)
  if (!run || (run.state !== 'failed' && run.state !== 'rolled_back')) throw refusal
  const account = await reopenIfCatalogOpen(deps, uid)
  if (!account || !catalogIsOpen(account)) throw refusal
  return { account, run, reconcileRequired: false }
}

export async function runMigrationAction(
  deps: MigrationDeps, uid: string, request: MigrationRequest,
): Promise<MigrationOutcome> {
  const { store, fence } = deps
  const { action, runId } = request
  // No account can start, move or undo a migration before its uid is named.
  if (!deps.allowList.has(uid)) throw new VaultHttpError(403, 'migration_not_allowed')
  switch (action) {
    case 'start':
      return { ...(await store.startMigration(uid, runId)), reconcileRequired: false }
    case 'checkpoint':
      return {
        ...(await store.checkpointMigration(uid, runId, request.checkpoint as JsonObject)),
        reconcileRequired: false,
      }
    case 'counts':
      return {
        ...(await store.recordMigrationCounts(uid, runId, request.counts as { source: JsonObject; vault: JsonObject })),
        reconcileRequired: false,
      }
    case 'fail': {
      let result
      try {
        result = await store.failMigration(uid, runId, request.error ?? 'failed')
      } catch (err) {
        return clearLeftoverFence(deps, uid, runId, err)
      }
      // The run never fenced the catalog. If a fence write reached Firestore
      // before the run gave up, this reopens it.
      await reopenIfCatalogOpen(deps, uid)
      return { ...result, reconcileRequired: false }
    }
    case 'fence': {
      await requireRunState(store, uid, runId, 'fence', ['copying', 'verifying', 'fenced'])
      // Firestore first. If the process dies here the client can no longer write
      // to Firestore and the catalog still says copying: closed, and the repeated
      // fence finishes the job.
      await setFence(fence, uid, 'vault')
      const fenced = await store.fenceMigration(uid, runId)
      // Written again after the catalog: see reopen().
      await setFence(fence, uid, 'vault')
      return { ...fenced, reconcileRequired: false }
    }
    case 'switch': {
      await requireRunState(store, uid, runId, 'switch', ['fenced', 'switched'])
      // Already "vault" since the fence. Written again so an account can never
      // reach backend vault in the catalog with the Firestore side open.
      await setFence(fence, uid, 'vault')
      const switched = await store.switchMigration(uid, runId, { storageKind: request.storageKind })
      await setFence(fence, uid, 'vault')
      return { ...switched, reconcileRequired: false }
    }
    case 'rollback': {
      // Catalog first. It refuses a new generation of vault writers before
      // Firestore reopens. If the process dies before the Firestore write the
      // account stays closed, and the repeated rollback reopens it.
      let result
      try {
        result = await store.rollbackMigration(uid, runId)
      } catch (err) {
        return clearLeftoverFence(deps, uid, runId, err)
      }
      // After a vault write the catalog only pauses writers and asks for a
      // reconcile. Firestore stays fenced: it is behind the vault. The same
      // holds when another run still fences the account.
      if (!result.reconcileRequired && catalogIsOpen(result.account)) await reopen(deps, uid)
      return result
    }
  }
}
