// One vault session: everything the repositories need for one signed-in
// account, built once and torn down when that account signs out or another
// signs in.
//
// A session owns the object store, the catalog client, the pending operation
// store, the sync engine, the reader and the cache of decoded models. Tearing
// it down aborts requests in flight and empties every in-memory cache. It does
// not touch the pending operation store: changes staged by this account stay on
// the device, invisible to any other account, until this account signs in
// again and the engine resumes them.

import type { ObjectStore, StoredObject } from '@argo/vault'
import type { CatalogApi, VaultAccount } from '../sync/catalogClient'
import { VaultSyncEngine, type SyncStatus } from '../sync/engine'
import { PendingOperationStore } from '../sync/pendingStore'
import { VaultReader } from './reader'
import { BoundedCache, roughSize } from './sessionCache'

export type SessionStore = ObjectStore & {
  getMany?: (keys: string[]) => Promise<(StoredObject | null)[]>
  dispose?: () => void
}

/**
 * The server's chunk index for search, kept in step with committed entries.
 * Both calls are side effects of a save: they must never throw into it.
 */
export interface EntrySearchIndex {
  index(entryId: string, content: string, createdAt: Date, revision: number): Promise<unknown>
  remove(entryId: string): Promise<unknown>
}

export interface VaultSessionParts {
  uid: string
  account: Pick<VaultAccount, 'vaultId' | 'storageGeneration' | 'headRevision' | 'fileMode' | 'documentFormat'>
  store: SessionStore
  catalog: CatalogApi
  pending: PendingOperationStore
  dek: () => CryptoKey
  deviceId: string
  now?: () => number
  /** Decoded model cache budget. Defaults: 600 models, 8 MiB. */
  maxDecoded?: number
  maxDecodedBytes?: number
  /** How often the catalog is asked for changes while a screen is subscribed. 0 turns polling off. */
  pollMs?: number
  /** Passed to the sync engine. Default true. */
  autoDrain?: boolean
  /** Where committed entries are indexed for search. Omitted: nothing is indexed. */
  searchIndex?: EntrySearchIndex
}

export class VaultSession {
  readonly uid: string
  readonly vaultId: string
  readonly store: SessionStore
  readonly catalog: CatalogApi
  readonly pending: PendingOperationStore
  readonly engine: VaultSyncEngine
  readonly reader: VaultReader
  readonly dek: () => CryptoKey
  readonly now: () => number
  readonly searchIndex: EntrySearchIndex | null
  /** Decoded (decrypted) models, keyed by the sealed record they came from. Session memory only. */
  readonly decoded: BoundedCache<object, unknown>
  private readonly pollMs: number
  private watchers = 0
  private timer: ReturnType<typeof setInterval> | null = null
  private closed = false
  private started: Promise<SyncStatus> | null = null

  constructor(parts: VaultSessionParts) {
    this.uid = parts.uid
    this.vaultId = parts.account.vaultId
    this.store = parts.store
    this.catalog = parts.catalog
    this.pending = parts.pending
    this.dek = parts.dek
    this.now = parts.now ?? Date.now
    this.pollMs = parts.pollMs ?? 0
    this.searchIndex = parts.searchIndex ?? null
    this.engine = new VaultSyncEngine({
      uid: parts.uid,
      vaultId: parts.account.vaultId,
      storageGeneration: parts.account.storageGeneration,
      fileMode: parts.account.fileMode,
      metadataOnly: !!parts.account.documentFormat,
      store: parts.store,
      catalog: parts.catalog,
      pending: parts.pending,
      dek: parts.dek,
      deviceId: parts.deviceId,
      now: parts.now,
      autoDrain: parts.autoDrain,
    })
    this.reader = new VaultReader({
      uid: parts.uid,
      vaultId: parts.account.vaultId,
      store: parts.store,
      catalog: parts.catalog,
      engine: this.engine,
      dek: parts.dek,
      cursor: parts.account.headRevision,
    })
    this.decoded = new BoundedCache(parts.maxDecoded ?? 600, parts.maxDecodedBytes ?? 8 * (1 << 20), roughSize)
  }

  get disposed(): boolean {
    return this.closed
  }

  /** Load the queue an earlier session left and start syncing. Safe to call more than once. */
  start(): Promise<SyncStatus> {
    if (!this.started) this.started = this.engine.start()
    return this.started
  }

  /** Decode a record once per session; later calls for the same record reuse the result. */
  async decode<T>(record: object, decodeRecord: () => Promise<T>): Promise<T> {
    const cached = this.decoded.get(record)
    if (cached !== undefined) return cached as T
    const value = await decodeRecord()
    if (!this.closed && value !== undefined) this.decoded.set(record, value)
    return value
  }

  /** Pull remote changes and push local ones. */
  async refresh(): Promise<void> {
    if (this.closed) return
    await this.reader.sync()
    await this.engine.drain()
  }

  /** Keep the catalog polled while a screen is subscribed. Returns the release function. */
  watch(): () => void {
    this.watchers++
    if (!this.timer && this.pollMs > 0 && !this.closed) {
      this.timer = setInterval(() => void this.refresh().catch(() => {}), this.pollMs)
    }
    let released = false
    return () => {
      if (released) return
      released = true
      this.watchers--
      if (this.watchers <= 0 && this.timer) {
        clearInterval(this.timer)
        this.timer = null
      }
    }
  }

  /** End the session. Staged changes stay in the pending store for this account. */
  dispose(): void {
    if (this.closed) return
    this.closed = true
    if (this.timer) clearInterval(this.timer)
    this.timer = null
    this.engine.dispose()
    this.reader.dispose()
    this.decoded.clear()
    this.store.dispose?.()
  }
}
