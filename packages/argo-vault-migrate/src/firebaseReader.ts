// FirestoreReader over the Firebase web SDK.
//
// The SDK functions are passed in, not imported: the web app and the tests
// each hand over the functions of their own copy of the SDK, so there is never
// a second instance of it. Only read functions are part of the contract below,
// so this adapter cannot write or delete.

import { DOCUMENT_ID, MissingIndexError, type FirestoreReader, type SourceCollection, type SourceDoc, type SourceFilter } from './source.ts'

/* eslint-disable @typescript-eslint/no-explicit-any */
export interface FirestoreSdk {
  collection: (db: any, path: string) => any
  doc: (db: any, path: string) => any
  getDoc: (ref: any) => Promise<{ exists(): boolean; id: string; data(): any }>
  /** Use the server variant (`getDocsFromServer`) so a local cache never stands in for the source. */
  getDocs: (query: any) => Promise<{ docs: { id: string; data(): any }[] }>
  getCountFromServer: (query: any) => Promise<{ data(): { count: number } }>
  query: (ref: any, ...constraints: any[]) => any
  where: (field: any, op: any, value: any) => any
  orderBy: (field: any) => any
  startAfter: (...values: any[]) => any
  limit: (n: number) => any
  documentId: () => any
  Timestamp: { fromMillis(ms: number): any }
}

function isMissingIndex(err: unknown): boolean {
  const e = err as { code?: unknown; message?: unknown }
  return e?.code === 'failed-precondition' && /index/i.test(String(e?.message ?? ''))
}

export function createFirebaseReader(db: unknown, sdk: FirestoreSdk): FirestoreReader {
  const field = (name: string): any => (name === DOCUMENT_ID ? sdk.documentId() : name)
  const filters = (list: SourceFilter[] | undefined): any[] =>
    (list ?? []).map((f) =>
      sdk.where(
        field(f.field),
        f.op,
        typeof f.value === 'object' ? sdk.Timestamp.fromMillis(f.value.timestampMs) : f.value,
      ),
    )
  const base = (collection: SourceCollection): any[] => [sdk.collection(db, collection.path), ...filters(collection.filters)]

  return {
    async getDoc(path) {
      const snap = await sdk.getDoc(sdk.doc(db, path))
      return snap.exists() ? { id: snap.id, data: snap.data() ?? {} } : null
    },
    async getPage(query) {
      const [ref, ...constraints] = base(query)
      const order = query.orderBy ?? DOCUMENT_ID
      if (order === DOCUMENT_ID) {
        constraints.push(sdk.orderBy(sdk.documentId()))
        if (query.startAfterId !== undefined) constraints.push(sdk.startAfter(query.startAfterId))
      } else {
        constraints.push(sdk.orderBy(order), sdk.orderBy(sdk.documentId()))
        if (query.startAfter !== undefined) constraints.push(sdk.startAfter(query.startAfter.value, query.startAfter.id))
      }
      constraints.push(sdk.limit(query.limit))
      try {
        const snap = await sdk.getDocs(sdk.query(ref, ...constraints))
        return snap.docs.map((d): SourceDoc => ({ id: d.id, data: d.data() ?? {} }))
      } catch (err) {
        if (isMissingIndex(err)) throw new MissingIndexError()
        throw err
      }
    },
    async count(collection) {
      const [ref, ...constraints] = base(collection)
      const snap = await sdk.getCountFromServer(sdk.query(ref, ...constraints))
      return snap.data().count
    },
  }
}
