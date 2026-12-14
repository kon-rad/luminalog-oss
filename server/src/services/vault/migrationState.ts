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
//   fence, switch: Firestore field first ("vault"), then the catalog.
//   rollback:      catalog first, then the Firestore field ("firestore").
//
// Every action is idempotent, so the caller repeats it after a crash.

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

/** Actions that move an account off Firestore. Only allow-listed uids may run them. */
const GATED: ReadonlySet<MigrationActionName> = new Set(['fence', 'switch'])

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

export async function runMigrationAction(
  deps: MigrationDeps, uid: string, request: MigrationRequest,
): Promise<MigrationOutcome> {
  const { store, fence } = deps
  const { action, runId } = request
  if (GATED.has(action) && !deps.allowList.has(uid)) {
    throw new VaultHttpError(403, 'migration_not_allowed')
  }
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
    case 'fail':
      return { ...(await store.failMigration(uid, runId, request.error ?? 'failed')), reconcileRequired: false }
    case 'fence':
      await requireRunState(store, uid, runId, 'fence', ['copying', 'verifying', 'fenced'])
      // Firestore first. If the process dies here the client can no longer write
      // to Firestore and the catalog still says copying: closed, and the repeated
      // fence finishes the job.
      await setFence(fence, uid, 'vault')
      return { ...(await store.fenceMigration(uid, runId)), reconcileRequired: false }
    case 'switch':
      await requireRunState(store, uid, runId, 'switch', ['fenced', 'switched'])
      // Already "vault" since the fence. Written again so an account can never
      // reach backend vault in the catalog with the Firestore side open.
      await setFence(fence, uid, 'vault')
      return { ...(await store.switchMigration(uid, runId, { storageKind: request.storageKind })), reconcileRequired: false }
    case 'rollback': {
      // Catalog first. It refuses a new generation of vault writers before
      // Firestore reopens. If the process dies before the Firestore write the
      // account stays closed, and the repeated rollback reopens it.
      const result = await store.rollbackMigration(uid, runId)
      // After a vault write the catalog only pauses writers and asks for a
      // reconcile. Firestore stays fenced: it is behind the vault.
      if (!result.reconcileRequired) await setFence(fence, uid, 'firestore')
      return result
    }
  }
}
