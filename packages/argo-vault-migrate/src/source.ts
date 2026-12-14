// The read-only view of Firestore the migrator needs. There is no write and no
// delete in this interface, so no implementation of it can change source data.
//
// Every implementation reports documents as plain data. Timestamps may arrive
// as Firestore Timestamp objects ({ seconds, nanoseconds }), as Date or as
// epoch milliseconds: `readTimestamp` accepts all three.

export interface SourceDoc {
  id: string
  data: Record<string, unknown>
}

export interface SourceFilter {
  field: string
  op: '==' | '>' | '>='
  /** A string, number or boolean, or `{ timestampMs }` for a timestamp bound. */
  value: string | number | boolean | { timestampMs: number }
}

/** Field name that stands for the document ID in filters and ordering. */
export const DOCUMENT_ID = '__name__'

export interface SourceCollection {
  /** Collection path, for example `journals` or `chats/<id>/messages`. */
  path: string
  filters?: SourceFilter[]
}

export interface SourcePageQuery extends SourceCollection {
  /**
   * `__name__` (document ID, the default) or a field name. Paging by document
   * ID needs no composite index next to equality filters, and its cursor is an
   * exact, serializable string.
   */
  orderBy?: string
  /** Document ID of the last document of the previous page. Only with orderBy `__name__`. */
  startAfterId?: string
  /**
   * Cursor for ordering by a field: the field value exactly as the last
   * document carried it, and that document's ID as the tie break.
   */
  startAfter?: { value: unknown; id: string }
  /** Maximum number of documents returned. */
  limit: number
}

export interface FirestoreReader {
  /** One document, or null when it does not exist. Costs one read. */
  getDoc(path: string): Promise<SourceDoc | null>
  /** One bounded page. Costs one read per document, and one read when empty. */
  getPage(query: SourcePageQuery): Promise<SourceDoc[]>
  /** Server-side count. Costs one read per 1000 index entries, at least one. */
  count(query: SourceCollection): Promise<number>
}

/** A query the source refused because an index is missing. The migrator falls back to a wider read. */
export class MissingIndexError extends Error {
  constructor(message = 'The query needs an index that does not exist') {
    super(message)
    this.name = 'MissingIndexError'
  }
}

export interface SourceTimestamp {
  ms: number
  /** Nanoseconds past the millisecond, for ordering documents written in the same millisecond. */
  subMsNanos: number
}

export function readTimestamp(value: unknown): SourceTimestamp | null {
  if (value === null || value === undefined) return null
  if (typeof value === 'number') return Number.isFinite(value) ? { ms: Math.trunc(value), subMsNanos: 0 } : null
  if (value instanceof Date) {
    const ms = value.getTime()
    return Number.isNaN(ms) ? null : { ms, subMsNanos: 0 }
  }
  if (typeof value === 'object') {
    const v = value as { seconds?: unknown; nanoseconds?: unknown }
    if (typeof v.seconds === 'number' && typeof v.nanoseconds === 'number') {
      return {
        ms: v.seconds * 1000 + Math.floor(v.nanoseconds / 1_000_000),
        subMsNanos: v.nanoseconds % 1_000_000,
      }
    }
  }
  return null
}

export function isTimestampLike(value: unknown): boolean {
  if (value instanceof Date) return true
  if (!value || typeof value !== 'object') return false
  const v = value as { seconds?: unknown; nanoseconds?: unknown }
  return typeof v.seconds === 'number' && typeof v.nanoseconds === 'number'
}

/** Firestore bills one read per document, one for an empty result, one per 1000 counted entries. */
export function readsForPage(documents: number): number {
  return Math.max(1, documents)
}

export function readsForCount(count: number): number {
  return Math.max(1, Math.ceil(count / 1000))
}

/** Wraps a reader and adds up what the reads cost. */
export class CountingReader implements FirestoreReader {
  reads = 0
  private readonly inner: FirestoreReader
  constructor(inner: FirestoreReader) {
    this.inner = inner
  }
  async getDoc(path: string): Promise<SourceDoc | null> {
    const doc = await this.inner.getDoc(path)
    this.reads += 1
    return doc
  }
  async getPage(query: SourcePageQuery): Promise<SourceDoc[]> {
    const docs = await this.inner.getPage(query)
    this.reads += readsForPage(docs.length)
    return docs
  }
  async count(query: SourceCollection): Promise<number> {
    const n = await this.inner.count(query)
    this.reads += readsForCount(n)
    return n
  }
}
