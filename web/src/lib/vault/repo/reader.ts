// Reading a vault account: timeline pages and single items through the
// catalog, their records from the segments the catalog names, and on top of
// both the changes still waiting in this device's pending queue.
//
// A page is 20 refs. The segments those refs name are fetched in one batch
// (their URLs signed together) and opened once; every record of an opened
// segment is kept, so neighbours on the page and the next lookups cost no
// request. Records stay sealed in this cache: decrypting is the caller's step,
// into the session cache of decoded models.
//
// Both caches are bounded and live in memory only. Nothing decrypted is
// written to disk, and `clear` empties them when the session ends.

import {
  isConversation,
  isMessages,
  isTombstone,
  liveRecords,
  messagesBatchId,
  type ConversationRecord,
  type Message,
  type ObjectStore,
  type RecordDraft,
  type StoredObject,
  type VaultRecord,
} from '@argo/vault'
import type { CatalogApi, ItemRef, TimelineType } from '../sync/catalogClient'
import { openRecordObject } from '../sync/delta'
import type { VaultSyncEngine } from '../sync/engine'
import { compareIds } from './order'
import { BoundedCache, roughSize } from './sessionCache'

/** A record as the app should see it now: committed, or still pending on this device. */
export type ViewRecord = VaultRecord | RecordDraft

export interface Overlay {
  upserts: Map<string, RecordDraft>
  /** IDs of pending creates (the item did not exist when the change was staged). */
  created: Set<string>
  deleted: Set<string>
  appended: Map<string, Message[]>
}

export interface ReaderOptions {
  uid: string
  vaultId: string
  store: ObjectStore & { getMany?: (keys: string[]) => Promise<(StoredObject | null)[]> }
  catalog: CatalogApi
  engine: VaultSyncEngine
  dek: () => CryptoKey
  /** The catalog head when the session opened. Changes after it are pulled by `sync`. */
  cursor?: number
  /** Sealed record cache budget. Defaults: 4000 records, 24 MiB. */
  maxRecords?: number
  maxRecordBytes?: number
}

export interface TimelinePage {
  records: ViewRecord[]
  next: string | null
}

const MAX_REFS = 20_000

export class VaultReader {
  private readonly options: ReaderOptions
  /** Sealed records by `<itemId>@<revision>`. */
  private readonly records: BoundedCache<string, VaultRecord>
  /** The newest catalog ref known per item. `null`: known to be absent or deleted. */
  private readonly refs = new BoundedCache<string, ItemRef | null>(MAX_REFS)
  private cursor: number
  private headRevision: number
  private readonly listeners = new Set<(itemIds: string[]) => void>()
  private readonly unsubscribeEngine: () => void

  constructor(options: ReaderOptions) {
    this.options = options
    this.cursor = options.cursor ?? 0
    this.headRevision = this.cursor
    this.records = new BoundedCache<string, VaultRecord>(options.maxRecords ?? 4000, options.maxRecordBytes ?? 24 * (1 << 20), roughSize)
    this.unsubscribeEngine = options.engine.onChange((ids) => {
      // What the catalog says about these items may have changed. Ask again.
      for (const id of ids) this.refs.delete(id)
      this.emit(ids)
    })
  }

  /** Called with the IDs of items that changed, here or on another device. */
  subscribe(listener: (itemIds: string[]) => void): () => void {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }

  private emit(itemIds: string[]): void {
    if (itemIds.length === 0) return
    for (const listener of [...this.listeners]) listener(itemIds)
  }

  /** Cache sizes, for tests and diagnostics. */
  stats(): { records: number; recordBytes: number; refs: number } {
    return { records: this.records.size, recordBytes: this.records.weight, refs: this.refs.size }
  }

  clear(): void {
    this.records.clear()
    this.refs.clear()
  }

  dispose(): void {
    this.unsubscribeEngine()
    this.listeners.clear()
    this.clear()
  }

  // ---------------------------------------------------------------- pending overlay

  /** The changes staged on this device that the catalog does not show yet. */
  overlay(): Overlay {
    const overlay: Overlay = { upserts: new Map(), created: new Set(), deleted: new Set(), appended: new Map() }
    for (const operation of this.options.engine.pendingOperations()) {
      for (const m of operation.mutations) {
        if (m.kind === 'upsert') {
          if (m.baseRev === null && !overlay.upserts.has(m.id)) overlay.created.add(m.id)
          overlay.upserts.set(m.id, m.result)
          overlay.deleted.delete(m.id)
        } else if (m.kind === 'delete') {
          overlay.deleted.add(m.id)
          overlay.upserts.delete(m.id)
          overlay.created.delete(m.id)
          overlay.appended.delete(m.id)
        } else {
          const list = overlay.appended.get(m.conversationId) ?? []
          for (const message of m.messages) if (!list.some((x) => x.id === message.id)) list.push(message)
          overlay.appended.set(m.conversationId, list)
        }
      }
    }
    return overlay
  }

  private withAppended(record: ViewRecord, overlay: Overlay): ViewRecord {
    const appended = overlay.appended.get(record.id)
    if (!appended || appended.length === 0 || record.t !== 'conversation') return record
    const conversation = record as ConversationRecord
    return { ...conversation, updatedAtMs: Math.max(conversation.updatedAtMs, ...appended.map((m) => m.atMs)) }
  }

  // ---------------------------------------------------------------- catalog and segments

  private remember(ref: ItemRef): void {
    const known = this.refs.get(ref.itemId)
    if (!known || known.revision <= ref.revision) this.refs.set(ref.itemId, ref)
  }

  /** Fetch and open the segments the refs name, in one batch. Returns the records found. */
  async resolve(refs: ItemRef[]): Promise<Map<string, VaultRecord>> {
    const out = new Map<string, VaultRecord>()
    const missing: ItemRef[] = []
    for (const ref of refs) {
      const cached = this.records.get(`${ref.itemId}@${ref.revision}`)
      if (cached) out.set(ref.itemId, cached)
      else missing.push(ref)
    }
    if (missing.length === 0) return out
    const keys = [...new Set(missing.map((r) => r.segmentKey))]
    const { store } = this.options
    const objects = store.getMany ? await store.getMany(keys) : await Promise.all(keys.map((k) => store.get(k)))
    const dek = this.options.dek()
    const wanted = new Map(missing.map((r) => [`${r.itemId}@${r.revision}`, r]))
    for (let i = 0; i < keys.length; i++) {
      const object = objects[i]
      if (!object) continue
      const records = await openRecordObject(dek, this.options.vaultId, keys[i]!, object.bytes)
      for (const record of records) {
        const cacheKey = `${record.id}@${record.rev}`
        this.records.set(cacheKey, record)
        if (wanted.has(cacheKey)) out.set(record.id, record)
      }
    }
    return out
  }

  /** One page of live entries or conversations, newest first, pending changes applied. */
  async timeline(type: TimelineType, before: string | null = null): Promise<TimelinePage> {
    const page = await this.options.catalog.timeline(type, before)
    this.headRevision = Math.max(this.headRevision, page.headRevision)
    for (const ref of page.refs) this.remember(ref)
    const resolved = await this.resolve(page.refs)
    const overlay = this.overlay()
    const out: ViewRecord[] = []
    const seen = new Set<string>()
    for (const ref of page.refs) {
      seen.add(ref.itemId)
      if (overlay.deleted.has(ref.itemId)) continue
      const record = overlay.upserts.get(ref.itemId) ?? resolved.get(ref.itemId)
      if (record && record.t === type && !isTombstone(record as VaultRecord)) out.push(this.withAppended(record, overlay))
    }
    if (!before) {
      // Items created on this device that the catalog has not accepted yet.
      for (const id of overlay.created) {
        const record = overlay.upserts.get(id)
        if (record && record.t === type && !seen.has(id)) out.push(this.withAppended(record, overlay))
      }
    }
    out.sort(
      (a, b) =>
        (b as { createdAtMs: number }).createdAtMs - (a as { createdAtMs: number }).createdAtMs || compareIds(b.id, a.id),
    )
    return { records: out, next: page.next }
  }

  /** Live records by ID, pending changes applied. Absent and deleted items are left out. */
  async getMany(ids: string[]): Promise<Map<string, ViewRecord>> {
    const overlay = this.overlay()
    const out = new Map<string, ViewRecord>()
    const ask: string[] = []
    const known: ItemRef[] = []
    for (const id of new Set(ids)) {
      if (overlay.deleted.has(id)) continue
      const pending = overlay.upserts.get(id)
      if (pending) {
        out.set(id, this.withAppended(pending, overlay))
        continue
      }
      if (this.refs.has(id)) {
        const ref = this.refs.get(id)
        if (ref) known.push(ref)
      } else ask.push(id)
    }
    if (ask.length > 0) {
      const found = await this.options.catalog.items(ask)
      const byId = new Map(found.map((r) => [r.itemId, r]))
      for (const id of ask) {
        const ref = byId.get(id) ?? null
        this.refs.set(id, ref)
        if (ref) known.push(ref)
      }
    }
    const resolved = await this.resolve(known)
    for (const [id, record] of resolved) {
      if (!isTombstone(record)) out.set(id, this.withAppended(record, overlay))
    }
    return out
  }

  async get(id: string): Promise<ViewRecord | null> {
    return (await this.getMany([id])).get(id) ?? null
  }

  /** A conversation and its messages in order, including turns still pending on this device. */
  async messages(conversationId: string): Promise<{ conversation: ConversationRecord; messages: Message[] } | null> {
    const record = await this.get(conversationId)
    if (!record || !isConversation(record as VaultRecord)) return null
    const conversation = record as ConversationRecord
    const ids: string[] = []
    for (let batch = 0; batch < conversation.batchCount; batch++) ids.push(messagesBatchId(conversationId, batch))
    const batches = await this.getMany(ids)
    const messages: Message[] = []
    const present = new Set<string>()
    for (const id of ids) {
      const batch = batches.get(id)
      if (!batch || !isMessages(batch as VaultRecord)) continue
      for (const message of (batch as { messages: Message[] }).messages) {
        if (present.has(message.id)) continue
        present.add(message.id)
        messages.push(message)
      }
    }
    const appended = (this.overlay().appended.get(conversationId) ?? [])
      .filter((m) => !present.has(m.id))
      .sort((a, b) => a.atMs - b.atMs || compareIds(a.id, b.id))
    return { conversation, messages: [...messages, ...appended] }
  }

  /**
   * Every live record of one type, from the resolved vault head. Used for the
   * types the catalog has no listing route for (memories, reports).
   */
  async listType(type: string): Promise<ViewRecord[]> {
    if (this.options.engine.fileMode) {
      let cursor = 0
      const ids = new Set<string>()
      for (;;) {
        const page = await this.options.catalog.changes(cursor, 500)
        for (const row of page.items) {
          if (!row.deleted && row.itemType === type) {
            this.refs.delete(row.itemId)
            ids.add(row.itemId)
          }
        }
        if (!page.hasMore || page.cursor <= cursor) break
        cursor = page.cursor
      }
      for (const [id, row] of this.overlay().upserts) if (row.t === type) ids.add(id)
      return [...(await this.getMany([...ids])).values()]
    }
    let snapshot = await this.options.engine.head()
    if (snapshot.revision < this.headRevision) snapshot = await this.options.engine.head(true)
    const overlay = this.overlay()
    const out = new Map<string, ViewRecord>()
    for (const record of liveRecords(snapshot.state)) {
      if (record.t === type && !overlay.deleted.has(record.id)) out.set(record.id, record)
    }
    for (const [id, record] of overlay.upserts) if (record.t === type) out.set(id, record)
    return [...out.values()]
  }

  /** Pull what changed in the catalog since the last call. Returns the IDs of changed items. */
  async sync(): Promise<string[]> {
    const changed: string[] = []
    for (;;) {
      const page = await this.options.catalog.changes(this.cursor)
      this.headRevision = Math.max(this.headRevision, page.headRevision)
      for (const item of page.items) {
        changed.push(item.itemId)
        if (item.deleted) this.refs.set(item.itemId, null)
        else {
          const thumbnail = item.flags.thumbnailRef
          this.refs.set(item.itemId, {
            itemId: item.itemId,
            itemType: item.itemType,
            parentId: item.parentId,
            entryType: item.entryType,
            createdAtMs: item.createdAtMs,
            updatedAtMs: item.updatedAtMs,
            revision: item.revision,
            segmentKey: item.segmentKey,
            refs: item.refs,
            thumbnailRef: typeof thumbnail === 'string' && thumbnail.length > 0 ? thumbnail : null,
          })
        }
      }
      const advanced = page.cursor > this.cursor
      this.cursor = Math.max(this.cursor, page.cursor)
      if (!page.hasMore || !advanced) break
    }
    this.emit(changed)
    return changed
  }
}
