// The durable queue of changes that have not reached the vault and the catalog
// yet. It lives in IndexedDB, so it survives a reload, a crash and a restart
// of the browser.
//
// Rules this store keeps:
// - Every operation has a stable ID, assigned once when the change is staged
//   and reused by every retry, so a retry can never become a second revision.
// - Every row belongs to one account. A store opened for one account cannot
//   list, read, change or remove a row of another account, and signing in as
//   someone else removes nothing.
// - An operation leaves the queue only after the catalog accepted it (or the
//   vault head already held everything it wanted), or when the user explicitly
//   discards it. There is no size cap, no age limit and no automatic eviction.
// - Everything stored is already sealed with the data key. No plaintext.

import { openDB, type DBSchema, type IDBPDatabase } from 'idb'
import type { RecordDraft } from '@argo/vault'
import type { DeltaRow } from './catalogClient'
import type { ConflictNote, Mutation } from './mutations'

export type OperationState =
  /** Staged on this device. Nothing uploaded, or an upload was interrupted before the pointer write. */
  | 'staged'
  /** Segments and manifest are stored. The pointer write was about to be sent and may or may not have landed. */
  | 'objectsUploaded'
  /** The pointer names this operation's revision: the vault change is committed. The catalog does not know yet. */
  | 'pointerCommitted'
  /** The catalog accepted the revision. The row is removed right after. */
  | 'catalogCommitted'

/** The last pointer write this operation attempted. Written before the pointer request is sent. */
export interface CommitAttempt {
  baseRevision: number
  revision: number
  manifestKey: string
  /** Segment objects written for this revision, over every attempt at it. */
  segmentKeys: string[]
  /** The records planned for the revision. */
  records: RecordDraft[]
  notes: ConflictNote[]
}

/** What the catalog must be told once the pointer is committed. */
export interface CommittedRevision {
  storageGeneration: number
  expectedPredecessor: number
  revision: number
  manifestKey: string
  manifestSha256: string
  delta: DeltaRow[]
}

export interface PendingOperation {
  uid: string
  operationId: string
  /** Order of staging within the account. Operations are committed in this order. */
  seq: number
  createdAtMs: number
  vaultId: string
  storageGeneration: number
  state: OperationState
  mutations: Mutation[]
  /** Already encrypted media to store with the commit. */
  objects?: { key: string; bytes: Uint8Array }[]
  attempt?: CommitAttempt
  committed?: CommittedRevision
  notes?: ConflictNote[]
}

export interface NewOperation {
  operationId?: string
  createdAtMs: number
  vaultId: string
  storageGeneration: number
  mutations: Mutation[]
  objects?: { key: string; bytes: Uint8Array }[]
}

/** An attempt to remove a change that is not committed and was not explicitly discarded. */
export class UncommittedOperationError extends Error {
  readonly operationId: string
  constructor(operationId: string) {
    super(`Operation ${operationId} is not committed and cannot be removed`)
    this.name = 'UncommittedOperationError'
    this.operationId = operationId
  }
}

interface SyncDB extends DBSchema {
  operations: {
    key: [string, string]
    value: PendingOperation
    indexes: { byAccount: [string, number] }
  }
  meta: {
    key: [string, string]
    value: { uid: string; name: string; value: unknown }
  }
}

export const SYNC_DB_NAME = 'argo-vault-sync'

const connections = new Map<string, Promise<IDBPDatabase<SyncDB>>>()

// Lazy, client-only. Never touches `indexedDB` at module load time (SSR-safe).
function connect(name: string): Promise<IDBPDatabase<SyncDB>> {
  if (typeof indexedDB === 'undefined') {
    throw new Error('pendingStore: indexedDB is unavailable (this module is client-only)')
  }
  let db = connections.get(name)
  if (!db) {
    db = openDB<SyncDB>(name, 1, {
      upgrade(upgrading) {
        const operations = upgrading.createObjectStore('operations', { keyPath: ['uid', 'operationId'] })
        operations.createIndex('byAccount', ['uid', 'seq'], { unique: true })
        upgrading.createObjectStore('meta', { keyPath: ['uid', 'name'] })
      },
    })
    connections.set(name, db)
  }
  return db
}

/** Test support: forget open connections so a test can simulate a reload. */
export async function closeSyncConnections(): Promise<void> {
  for (const db of connections.values()) (await db).close()
  connections.clear()
}

export class PendingOperationStore {
  readonly uid: string
  private readonly dbName: string

  constructor(uid: string, dbName: string = SYNC_DB_NAME) {
    if (!uid) throw new Error('pendingStore: an account is required')
    this.uid = uid
    this.dbName = dbName
  }

  private db(): Promise<IDBPDatabase<SyncDB>> {
    return connect(this.dbName)
  }

  private range(): IDBKeyRange {
    return IDBKeyRange.bound([this.uid, -Infinity], [this.uid, Infinity])
  }

  /** Stage a change. The row is durable when this resolves. */
  async add(input: NewOperation): Promise<PendingOperation> {
    const db = await this.db()
    const tx = db.transaction('operations', 'readwrite')
    const last = await tx.store.index('byAccount').openCursor(this.range(), 'prev')
    const operation: PendingOperation = {
      uid: this.uid,
      operationId: input.operationId ?? crypto.randomUUID(),
      seq: (last?.value.seq ?? 0) + 1,
      createdAtMs: input.createdAtMs,
      vaultId: input.vaultId,
      storageGeneration: input.storageGeneration,
      state: 'staged',
      mutations: input.mutations,
      ...(input.objects && input.objects.length > 0 ? { objects: input.objects } : {}),
    }
    await tx.store.add(operation)
    await tx.done
    return operation
  }

  /** This account's operations in staging order. */
  async list(): Promise<PendingOperation[]> {
    return (await this.db()).getAllFromIndex('operations', 'byAccount', this.range())
  }

  async get(operationId: string): Promise<PendingOperation | undefined> {
    return (await this.db()).get('operations', [this.uid, operationId])
  }

  /** Number of changes that are not in the catalog yet. Ask before signing out when it is not zero. */
  async count(): Promise<number> {
    return (await this.db()).countFromIndex('operations', 'byAccount', this.range())
  }

  /** Change the progress fields of an operation. Identity, order and mutations never change. */
  async update(
    operationId: string,
    patch: Partial<Pick<PendingOperation, 'state' | 'attempt' | 'committed' | 'notes'>>,
  ): Promise<PendingOperation> {
    const db = await this.db()
    const tx = db.transaction('operations', 'readwrite')
    const current = await tx.store.get([this.uid, operationId])
    if (!current) throw new Error(`pendingStore: no operation ${operationId} for this account`)
    const next: PendingOperation = { ...current, ...patch }
    await tx.store.put(next)
    await tx.done
    return next
  }

  /** Remove an operation the catalog accepted. Refuses anything else. */
  async complete(operationId: string): Promise<void> {
    const db = await this.db()
    const tx = db.transaction('operations', 'readwrite')
    const current = await tx.store.get([this.uid, operationId])
    if (current) {
      if (current.state !== 'catalogCommitted') {
        tx.abort()
        await tx.done.catch(() => {})
        throw new UncommittedOperationError(operationId)
      }
      await tx.store.delete([this.uid, operationId])
    }
    await tx.done
  }

  /**
   * Remove an uncommitted operation because the user chose to lose it. The
   * caller must have asked: this is the only way an uncommitted change leaves
   * the device.
   */
  async discard(operationId: string, confirmation: { confirmedByUser: true }): Promise<void> {
    if (confirmation?.confirmedByUser !== true) throw new UncommittedOperationError(operationId)
    await (await this.db()).delete('operations', [this.uid, operationId])
  }

  async getMeta<T>(name: string): Promise<T | undefined> {
    const row = await (await this.db()).get('meta', [this.uid, name])
    return row?.value as T | undefined
  }

  async setMeta(name: string, value: unknown): Promise<void> {
    await (await this.db()).put('meta', { uid: this.uid, name, value })
  }

  /** The device ID of this browser for this account. Created once, then stable. */
  async deviceId(): Promise<string> {
    const db = await this.db()
    const tx = db.transaction('meta', 'readwrite')
    const existing = await tx.store.get([this.uid, 'deviceId'])
    if (existing && typeof existing.value === 'string') {
      await tx.done
      return existing.value
    }
    const created = `web-${crypto.randomUUID()}`
    await tx.store.put({ uid: this.uid, name: 'deviceId', value: created })
    await tx.done
    return created
  }
}
