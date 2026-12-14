// Two sources for the same scenarios: the Firestore emulator, read through the
// Firebase web SDK as the signed-in user with the repository's security rules
// enforced, and an in-memory reader for runs without Java or the emulator.
//
// Seed data marks a timestamp as { $ts: [seconds, nanoseconds] }; each backend
// turns it into its own timestamp value.

import { deleteApp, initializeApp, type FirebaseApp } from 'firebase/app'
import {
  collection, connectFirestoreEmulator, deleteDoc, doc, documentId, getCountFromServer, getDocFromServer,
  getDocsFromServer, getFirestore, limit, orderBy, query, setDoc, startAfter, Timestamp, where, type Firestore,
} from 'firebase/firestore'
import {
  createFirebaseReader, DOCUMENT_ID, MissingIndexError, readTimestamp,
  type FirestoreReader, type SourceCollection, type SourceDoc, type SourceFilter, type SourcePageQuery,
} from '../../src/index.ts'

export type SeedData = Record<string, unknown>

export function ts(ms: number, extraNanos = 0): { $ts: [number, number] } {
  return { $ts: [Math.floor(ms / 1000), (ms % 1000) * 1_000_000 + extraNanos] }
}

function convert(value: unknown, make: (seconds: number, nanos: number) => unknown): unknown {
  if (Array.isArray(value)) return value.map((v) => convert(v, make))
  if (value && typeof value === 'object') {
    const marker = (value as { $ts?: [number, number] }).$ts
    if (Array.isArray(marker)) return make(marker[0], marker[1])
    const out: Record<string, unknown> = {}
    for (const [k, v] of Object.entries(value)) out[k] = convert(v, make)
    return out
  }
  return value
}

export interface SourceBackend {
  name: 'emulator' | 'memory'
  /** Read-only view as the signed-in user. */
  reader(uid: string): FirestoreReader
  /** Test-side writes, as an administrator. The migrator never gets this. */
  set(path: string, id: string, data: SeedData): Promise<void>
  remove(path: string, id: string): Promise<void>
  /** Every document under the given collection paths, as stable JSON. */
  dump(paths: string[]): Promise<string>
  close(): Promise<void>
}

// ---------------------------------------------------------------- memory

type Stored = Map<string, Map<string, Record<string, unknown>>>

function compare(a: unknown, b: unknown): number {
  const ta = readTimestamp(a)
  const tb = readTimestamp(b)
  if (ta && tb && typeof a === 'object' && typeof b === 'object') {
    return ta.ms !== tb.ms ? ta.ms - tb.ms : ta.subMsNanos - tb.subMsNanos
  }
  if (typeof a === 'number' && typeof b === 'number') return a - b
  const sa = String(a)
  const sb = String(b)
  return sa < sb ? -1 : sa > sb ? 1 : 0
}

function matches(id: string, data: Record<string, unknown>, filter: SourceFilter): boolean {
  const held = filter.field === DOCUMENT_ID ? id : data[filter.field]
  if (held === undefined) return false
  const bound = typeof filter.value === 'object' ? { seconds: Math.floor(filter.value.timestampMs / 1000), nanoseconds: (filter.value.timestampMs % 1000) * 1_000_000 } : filter.value
  if (filter.op === '==') return held === bound
  const order = compare(held, bound)
  return filter.op === '>' ? order > 0 : order >= 0
}

export class MemorySource implements SourceBackend {
  readonly name = 'memory' as const
  private readonly stored: Stored = new Map()
  /** Make the narrow journals query fail as it does without the composite index. */
  journalsIndexMissing = false

  private select(collection: SourceCollection): SourceDoc[] {
    const docs = [...(this.stored.get(collection.path) ?? new Map()).entries()]
    return docs
      .filter(([id, data]) => (collection.filters ?? []).every((f) => matches(id, data, f)))
      .map(([id, data]) => ({ id, data: structuredClone(data) }))
  }

  reader(): FirestoreReader {
    return {
      getDoc: async (path) => {
        const cut = path.lastIndexOf('/')
        const data = this.stored.get(path.slice(0, cut))?.get(path.slice(cut + 1))
        return data ? { id: path.slice(cut + 1), data: structuredClone(data) } : null
      },
      getPage: async (q: SourcePageQuery) => {
        const order = q.orderBy ?? DOCUMENT_ID
        if (this.journalsIndexMissing && q.path === 'journals' && order !== DOCUMENT_ID) throw new MissingIndexError()
        let docs = this.select(q)
        if (order === DOCUMENT_ID) {
          docs.sort((a, b) => compare(a.id, b.id))
          if (q.startAfterId !== undefined) docs = docs.filter((d) => d.id > q.startAfterId!)
        } else {
          docs = docs.filter((d) => d.data[order] !== undefined)
          docs.sort((a, b) => compare(a.data[order], b.data[order]) || compare(a.id, b.id))
          const after = q.startAfter
          if (after) {
            docs = docs.filter((d) => {
              const c = compare(d.data[order], after.value)
              return c > 0 || (c === 0 && d.id > after.id)
            })
          }
        }
        return docs.slice(0, q.limit)
      },
      count: async (c) => this.select(c).length,
    }
  }

  async set(path: string, id: string, data: SeedData): Promise<void> {
    if (!this.stored.has(path)) this.stored.set(path, new Map())
    this.stored.get(path)!.set(id, convert(data, (seconds, nanoseconds) => ({ seconds, nanoseconds })) as Record<string, unknown>)
  }

  async remove(path: string, id: string): Promise<void> {
    this.stored.get(path)?.delete(id)
  }

  async dump(paths: string[]): Promise<string> {
    const out: Record<string, unknown> = {}
    for (const path of [...paths].sort()) {
      const docs = [...(this.stored.get(path) ?? new Map()).entries()].sort(([a], [b]) => compare(a, b))
      out[path] = docs
    }
    return JSON.stringify(out)
  }

  async close(): Promise<void> {}
}

// ---------------------------------------------------------------- emulator

const SDK = {
  collection, doc, query, where, orderBy, startAfter, limit, documentId, Timestamp,
  getDoc: getDocFromServer,
  getDocs: getDocsFromServer,
  getCountFromServer,
}

export class EmulatorSource implements SourceBackend {
  readonly name = 'emulator' as const
  private static next = 0
  /** A demo project of its own, so two seeds never share a document. Demo projects never reach a real backend. */
  private readonly project = `demo-argo-vault-migrate-${process.pid}-${EmulatorSource.next++}`
  private readonly host: string
  private readonly port: number
  private readonly apps: FirebaseApp[] = []
  private readonly users = new Map<string, Firestore>()
  private readonly admin: Firestore

  constructor(address: string) {
    const [host, port] = address.split(':')
    this.host = host ?? '127.0.0.1'
    this.port = Number(port)
    if (!/^(127\.0\.0\.1|localhost|\[::1\])$/.test(this.host)) throw new Error('The emulator must be on loopback')
    this.admin = this.connect('admin', 'owner')
  }

  private connect(name: string, token: 'owner' | { sub: string }): Firestore {
    const app = initializeApp({ projectId: this.project }, `${name}-${this.apps.length}-${Date.now()}`)
    this.apps.push(app)
    const db = getFirestore(app)
    connectFirestoreEmulator(db, this.host, this.port, { mockUserToken: token })
    return db
  }

  /** Signed in as `uid`: the security rules apply to every read. */
  userDb(uid: string): Firestore {
    let db = this.users.get(uid)
    if (!db) {
      db = this.connect(`user-${uid}`, { sub: uid })
      this.users.set(uid, db)
    }
    return db
  }

  reader(uid: string): FirestoreReader {
    return createFirebaseReader(this.userDb(uid), SDK)
  }

  async set(path: string, id: string, data: SeedData): Promise<void> {
    await setDoc(doc(this.admin, `${path}/${id}`), convert(data, (s, n) => new Timestamp(s, n)) as Record<string, unknown>)
  }

  async remove(path: string, id: string): Promise<void> {
    await deleteDoc(doc(this.admin, `${path}/${id}`))
  }

  async dump(paths: string[]): Promise<string> {
    const out: Record<string, unknown> = {}
    for (const path of [...paths].sort()) {
      const snap = await getDocsFromServer(query(collection(this.admin, path), orderBy(documentId())))
      out[path] = snap.docs.map((d) => [d.id, d.data()])
    }
    return JSON.stringify(out)
  }

  async close(): Promise<void> {
    await Promise.all(this.apps.map((app) => deleteApp(app)))
  }
}

export function emulatorAddress(): string | null {
  return process.env.FIRESTORE_EMULATOR_HOST ?? null
}

export function createBackend(): SourceBackend {
  const address = emulatorAddress()
  return address ? new EmulatorSource(address) : new MemorySource()
}
