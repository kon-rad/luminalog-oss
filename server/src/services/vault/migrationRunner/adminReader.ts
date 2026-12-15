// TEMPORARY (vault migration runner). Delete with the rest of this folder.
//
// The migrator's read-only view of Firestore, over the Firebase Admin SDK the
// API already holds. Only `get` and `count` are part of the contract below, so
// this adapter cannot write or delete. Every page is bounded by the migrator's
// page size: no collection is ever read in one call.

import {
  DOCUMENT_ID,
  MissingIndexError,
  type FirestoreReader,
  type SourceCollection,
  type SourceDoc,
  type SourceFilter,
} from './pkg.ts'

/* eslint-disable @typescript-eslint/no-explicit-any */

/** The read side of an Admin query. */
export interface AdminQuery {
  where(field: any, op: any, value: any): AdminQuery
  orderBy(field: any): AdminQuery
  startAfter(...values: any[]): AdminQuery
  limit(n: number): AdminQuery
  get(): Promise<{ docs: { id: string; data(): any }[] }>
  count(): { get(): Promise<{ data(): { count: number } }> }
}

/** The part of the Admin Firestore API the reader needs. */
export interface AdminFirestore {
  doc(path: string): { get(): Promise<{ exists: boolean; id: string; data(): any }> }
  collection(path: string): AdminQuery
}

export interface AdminSdk {
  /** `FieldPath.documentId()`. */
  documentId(): unknown
  /** `Timestamp.fromMillis`. */
  timestampFromMillis(ms: number): unknown
}

function isMissingIndex(err: unknown): boolean {
  const e = err as { code?: unknown; message?: unknown }
  // The Admin SDK reports gRPC status 9 (FAILED_PRECONDITION); the web SDK the string.
  const precondition = e?.code === 9 || e?.code === 'failed-precondition'
  return precondition && /index/i.test(String(e?.message ?? ''))
}

export function createAdminReader(db: AdminFirestore, sdk: AdminSdk): FirestoreReader {
  const field = (name: string): unknown => (name === DOCUMENT_ID ? sdk.documentId() : name)
  const base = (collection: SourceCollection): AdminQuery => {
    let query = db.collection(collection.path)
    for (const f of (collection.filters ?? []) as SourceFilter[]) {
      const value = typeof f.value === 'object' ? sdk.timestampFromMillis(f.value.timestampMs) : f.value
      query = query.where(field(f.field), f.op, value)
    }
    return query
  }

  return {
    async getDoc(path) {
      const snap = await db.doc(path).get()
      return snap.exists ? { id: snap.id, data: snap.data() ?? {} } : null
    },
    async getPage(query) {
      let q = base(query)
      const order = query.orderBy ?? DOCUMENT_ID
      if (order === DOCUMENT_ID) {
        q = q.orderBy(sdk.documentId())
        if (query.startAfterId !== undefined) q = q.startAfter(query.startAfterId)
      } else {
        q = q.orderBy(order).orderBy(sdk.documentId())
        if (query.startAfter !== undefined) q = q.startAfter(query.startAfter.value, query.startAfter.id)
      }
      try {
        const snap = await q.limit(query.limit).get()
        return snap.docs.map((d): SourceDoc => ({ id: d.id, data: d.data() ?? {} }))
      } catch (err) {
        if (isMissingIndex(err)) throw new MissingIndexError()
        throw err
      }
    },
    async count(collection) {
      const snap = await base(collection).count().get()
      return snap.data().count
    },
  }
}
