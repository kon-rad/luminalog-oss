// TEMPORARY (vault migration runner). Delete with the rest of this folder.
//
// Test doubles for the runner: an in-memory Firestore with the Admin SDK's
// shape, an in-memory S3 client that honours If-Match and If-None-Match, and a
// synthetic account in the shape the clients write. Every text is invented and
// the data key is the public test key of the vault package.

import { createHash } from 'node:crypto'
import type { S3Client } from '@aws-sdk/client-s3'
import { fromHex, importDek, sealField, wrapDekForRecoveryCode } from './vendor/argo-vault/src/index.ts'
import { TEST_DEK_HEX, TEST_RECOVERY_CODE } from './vendor/argo-vault/src/testing.ts'
import type { AdminFirestore, AdminQuery, AdminSdk } from './adminReader.ts'

/* eslint-disable @typescript-eslint/no-explicit-any */

// ---------------------------------------------------------------- Firestore

/** Same surface as the Admin SDK's Timestamp: the values are behind getters. */
export class FakeTimestamp {
  private readonly _seconds: number
  private readonly _nanoseconds: number
  constructor(seconds: number, nanoseconds: number) {
    this._seconds = seconds
    this._nanoseconds = nanoseconds
  }
  get seconds(): number { return this._seconds }
  get nanoseconds(): number { return this._nanoseconds }
  static fromMillis(ms: number): FakeTimestamp {
    return new FakeTimestamp(Math.floor(ms / 1000), (ms % 1000) * 1_000_000)
  }
}

export const ts = (ms: number, extraNanos = 0): FakeTimestamp =>
  new FakeTimestamp(Math.floor(ms / 1000), (ms % 1000) * 1_000_000 + extraNanos)

const DOC_ID = Symbol('documentId')

function copy<T>(value: T): T {
  if (value instanceof FakeTimestamp) return value
  if (Array.isArray(value)) return value.map(copy) as unknown as T
  if (value && typeof value === 'object') {
    const out: Record<string, unknown> = {}
    for (const [k, v] of Object.entries(value)) out[k] = copy(v)
    return out as T
  }
  return value
}

function compare(a: unknown, b: unknown): number {
  if (a instanceof FakeTimestamp && b instanceof FakeTimestamp) {
    return a.seconds !== b.seconds ? a.seconds - b.seconds : a.nanoseconds - b.nanoseconds
  }
  if (typeof a === 'number' && typeof b === 'number') return a - b
  const sa = String(a)
  const sb = String(b)
  return sa < sb ? -1 : sa > sb ? 1 : 0
}

interface QueryState {
  path: string
  filters: { field: unknown; op: string; value: unknown }[]
  orders: unknown[]
  after: unknown[] | null
  limit: number | null
}

export class FakeFirestore implements AdminFirestore {
  private readonly stored = new Map<string, Map<string, Record<string, unknown>>>()
  /** Reads as Firestore bills them: one per document, one for an empty page, one per 1000 counted. */
  reads = 0
  /** Every write that reached this database, in order. */
  writes: { path: string; data: Record<string, unknown> }[] = []
  /** Every page query, as `path` and the number of documents it returned. */
  pages: { path: string; docs: number; afterId: unknown }[] = []
  /** Throw from here to fail a read. */
  beforeRead: ((path: string) => void) | null = null

  readonly sdk: AdminSdk = {
    documentId: () => DOC_ID,
    timestampFromMillis: (ms) => FakeTimestamp.fromMillis(ms),
  }

  /** Test-side write that is not recorded in `writes`. */
  seed(path: string, id: string, data: Record<string, unknown>): void {
    if (!this.stored.has(path)) this.stored.set(path, new Map())
    this.stored.get(path)!.set(id, copy(data))
  }

  clearDocuments(): void { this.stored.clear() }

  remove(path: string, id: string): void {
    this.stored.get(path)?.delete(id)
  }

  peek(path: string, id: string): Record<string, unknown> | undefined {
    return this.stored.get(path)?.get(id)
  }

  private split(path: string): [string, string] {
    const cut = path.lastIndexOf('/')
    return [path.slice(0, cut), path.slice(cut + 1)]
  }

  doc(path: string) {
    const [collection, id] = this.split(path)
    return {
      get: async () => {
        this.beforeRead?.(path)
        this.reads += 1
        const data = this.stored.get(collection)?.get(id)
        return { exists: data !== undefined, id, data: () => (data ? copy(data) : undefined) }
      },
      set: async (data: Record<string, unknown>, options: { merge: boolean }) => {
        this.writes.push({ path, data: copy(data) })
        const held = this.stored.get(collection)?.get(id)
        this.seed(collection, id, options.merge ? { ...(held ?? {}), ...data } : data)
      },
    }
  }

  private select(state: QueryState): { id: string; data: Record<string, unknown> }[] {
    const value = (id: string, data: Record<string, unknown>, field: unknown): unknown =>
      field === DOC_ID ? id : data[field as string]
    let docs = [...(this.stored.get(state.path) ?? new Map<string, Record<string, unknown>>()).entries()]
      .map(([id, data]) => ({ id, data }))
      .filter(({ id, data }) =>
        state.filters.every((f) => {
          const held = value(id, data, f.field)
          if (held === undefined) return false
          if (f.op === '==') return held === f.value
          const order = compare(held, f.value)
          return f.op === '>' ? order > 0 : order >= 0
        }),
      )
    const orders = state.orders.length > 0 ? state.orders : [DOC_ID]
    docs = docs.filter(({ id, data }) => orders.every((o) => value(id, data, o) !== undefined))
    docs.sort((a, b) => {
      for (const o of orders) {
        const c = compare(value(a.id, a.data, o), value(b.id, b.data, o))
        if (c !== 0) return c
      }
      return 0
    })
    if (state.after) {
      const after = state.after
      docs = docs.filter((d) => {
        for (let i = 0; i < after.length; i++) {
          const c = compare(value(d.id, d.data, orders[i]), after[i])
          if (c !== 0) return c > 0
        }
        return false
      })
    }
    return docs
  }

  private query(state: QueryState): AdminQuery {
    return {
      where: (field, op, value) => this.query({ ...state, filters: [...state.filters, { field, op, value }] }),
      orderBy: (field) => this.query({ ...state, orders: [...state.orders, field] }),
      startAfter: (...values) => this.query({ ...state, after: values }),
      limit: (n) => this.query({ ...state, limit: n }),
      get: async () => {
        this.beforeRead?.(state.path)
        const all = this.select(state)
        const docs = state.limit === null ? all : all.slice(0, state.limit)
        this.reads += Math.max(1, docs.length)
        this.pages.push({ path: state.path, docs: docs.length, afterId: state.after?.[state.after.length - 1] ?? null })
        return { docs: docs.map((d) => ({ id: d.id, data: () => copy(d.data) })) }
      },
      count: () => ({
        get: async () => {
          this.beforeRead?.(state.path)
          const count = this.select(state).length
          this.reads += Math.max(1, Math.ceil(count / 1000))
          return { data: () => ({ count }) }
        },
      }),
    }
  }

  collection(path: string): AdminQuery & { doc(id: string): ReturnType<FakeFirestore['doc']> } {
    return {
      ...this.query({ path, filters: [], orders: [], after: null, limit: null }),
      doc: (id: string) => this.doc(`${path}/${id}`),
    }
  }
}

// ---------------------------------------------------------------- S3

function s3Error(name: string, status: number): Error {
  return Object.assign(new Error(name), { name, $metadata: { httpStatusCode: status } })
}

export class FakeS3 {
  readonly objects = new Map<string, { bytes: Uint8Array; etag: string }>()
  /** Full keys written, in order. */
  puts: string[] = []
  /** Full keys fetched with GET. */
  gets: string[] = []
  heads = 0
  /** Largest object body that passed through a GET or a PUT. */
  largestBody = 0
  /** Throw from here to fail a request. */
  before: ((op: string, key: string) => void) | null = null

  /** Test-side write that is not recorded in `puts`. */
  seed(key: string, bytes: Uint8Array): void {
    this.objects.set(key, { bytes, etag: `"${createHash('md5').update(bytes).digest('hex')}"` })
  }

  readonly client = {
    send: async (command: any): Promise<any> => {
      const op = command.constructor.name as string
      const input = command.input as Record<string, any>
      const key = (input.Key ?? input.Prefix) as string
      this.before?.(op, key)
      const held = this.objects.get(key)
      switch (op) {
        case 'GetObjectCommand': {
          this.gets.push(key)
          if (!held) throw s3Error('NoSuchKey', 404)
          this.largestBody = Math.max(this.largestBody, held.bytes.length)
          return { ETag: held.etag, ContentLength: held.bytes.length, Body: { transformToByteArray: async () => held.bytes.slice() } }
        }
        case 'HeadObjectCommand': {
          this.heads++
          if (!held) throw s3Error('NotFound', 404)
          return { ETag: held.etag, ContentLength: held.bytes.length }
        }
        case 'PutObjectCommand': {
          if (input.IfNoneMatch === '*' && held) throw s3Error('PreconditionFailed', 412)
          if (input.IfMatch !== undefined && (!held || held.etag !== input.IfMatch)) throw s3Error('PreconditionFailed', 412)
          const bytes = new Uint8Array(input.Body as Uint8Array)
          this.largestBody = Math.max(this.largestBody, bytes.length)
          this.seed(key, bytes)
          this.puts.push(key)
          return { ETag: this.objects.get(key)!.etag }
        }
        case 'ListObjectsV2Command':
          return { Contents: [...this.objects.keys()].filter((k) => k.startsWith(key)).sort().map((Key) => ({ Key })), IsTruncated: false }
        default:
          throw new Error(`FakeS3: unexpected ${op}`)
      }
    },
  } as unknown as S3Client
}

// ---------------------------------------------------------------- seed

export const TEST_KEY_BYTES = (): Buffer => Buffer.from(fromHex(TEST_DEK_HEX))
export const TEST_KEY_BASE64 = (): string => TEST_KEY_BYTES().toString('base64')
/** A well-formed key that is not the account's. */
export const WRONG_KEY_BASE64 = (): string => Buffer.alloc(32, 7).toString('base64')

/** The test clock starts here. Everything seeded is older. */
export const T0 = Date.UTC(2026, 10, 1, 12, 0, 0)
const DAY = 24 * 3600 * 1000
const BASE = T0 - 30 * DAY

export interface SeedOptions {
  entries?: number
  chats?: number
  messagesPerChat?: number
  /** Characters of body text per entry. */
  entryChars?: number
}

export interface Seeded {
  uid: string
  dek: CryptoKey
  counts: { entry: number; conversation: number; message: number; report: number; memory: number; state: number; profile: number; preferences: number }
  /** Root-relative references of the media objects. */
  media: string[]
  entryText(id: string): string
}

/** Where seed documents go: the in-memory Firestore, or a collector for the emulator. */
export interface SeedTarget {
  seed(path: string, id: string, data: Record<string, unknown>): void
}

export async function seedAccount(db: SeedTarget, s3: FakeS3, uid: string, options: SeedOptions = {}): Promise<Seeded> {
  const dek = await importDek(fromHex(TEST_DEK_HEX))
  const enc = (text: string, aad: string) => sealField(dek, text, aad)
  const entries = options.entries ?? 12
  const chats = options.chats ?? 3
  const perChat = options.messagesPerChat ?? 9
  const filler = 'x'.repeat(Math.max(0, (options.entryChars ?? 0) - 40))
  const media: string[] = []
  const entryText = (id: string): string => `Body of ${id}. ${filler}`

  db.seed('users', uid, {
    displayName: 'Synthetic Tester',
    createdAt: ts(BASE - 100 * DAY),
    timezone: 'Europe/Warsaw',
    entitlement: { plan: 'pro' },
    zkKeyVersion: 1,
    wrappedKeys: { recovery: await wrapDekForRecoveryCode(fromHex(TEST_DEK_HEX), TEST_RECOVERY_CODE) },
    biography: await enc('I test journals for a living.', 'users.biography'),
    profileDetails: { goals: await enc('Ship the vault.', 'users.profileDetails.goals') },
    summaryConfig: { wordLength: 120 },
  })

  for (let i = 0; i < entries; i++) {
    const id = `j-${String(i).padStart(5, '0')}`
    const at = BASE + DAY + i * 60_000
    const voice = i === 0
    if (voice) {
      const ref = `journals/${id}/audio-1111.m4a`
      media.push(ref)
      s3.seed(`users/${uid}/${ref}`, new Uint8Array(900).fill(3))
    }
    db.seed('journals', id, {
      userId: uid,
      type: voice ? 'voice' : 'text',
      title: await enc(`Entry ${i}`, 'journals.title'),
      content: await enc(entryText(id), 'journals.content'),
      createdAt: ts(at, 123_456),
      updatedAt: ts(at + 60_000),
      media: voice ? [{ s3Key: `users/${uid}/${media[0]}`, kind: 'audio', durationSec: 61.2 }] : [],
      wordCount: 4,
      excludeFromShare: false,
    })
  }
  // Another account's entry in the same root collection. It must never be read.
  db.seed('journals', 'j-other', {
    userId: 'someone-else', type: 'text', title: 'plain', content: 'plain', createdAt: ts(BASE), updatedAt: ts(BASE), media: [],
  })

  for (let c = 0; c < chats; c++) {
    const id = `c-${String(c).padStart(4, '0')}`
    const start = BASE + 10 * DAY + c * 3600_000
    db.seed('chats', id, {
      userId: uid,
      kind: 'text',
      title: await enc(`Conversation ${c}`, 'chats.title'),
      createdAt: ts(start),
      lastMessageAt: ts(start + perChat * 1000),
    })
    for (let m = 0; m < perChat; m++) {
      // Document IDs deliberately do not sort like time.
      db.seed(`chats/${id}/messages`, `m${String((m * 37) % 100).padStart(2, '0')}x${String(m).padStart(4, '0')}`, {
        role: m % 2 === 0 ? 'user' : 'assistant',
        text: await enc(`message ${m} of conversation ${c}`, 'messages.text'),
        createdAt: ts(start + (m + 1) * 1000),
      })
    }
  }

  for (const [n, day] of [[0, '2026-10-05'], [1, '2026-10-06']] as const) {
    db.seed(`dailyReports/${uid}/days`, `${day}_${BASE + (3 + n) * DAY}`, {
      date: day,
      findings: await enc(`Findings for ${day}`, 'dailyReports.findings'),
      question: await enc(`A question for ${day}`, 'dailyReports.question'),
      emotionSummary: await enc('Mostly calm', 'dailyReports.emotionSummary'),
      insights: await enc(`Insights for ${day}`, 'dailyReports.insights'),
      totalWords: 400 + n, wordsToday: 120, streakCount: 3 + n,
      emotions: [{ name: 'calm', score: 0.7 }],
      sourceEntryIds: ['j-00000'],
      model: 'model-a',
      generatedAt: ts(BASE + (3 + n) * DAY),
    })
  }
  db.seed(`dailyEncouragements/${uid}/messages`, '2026-10-05-morning', {
    timeOfDay: 'morning',
    text: await enc('Encouragement', 'dailyEncouragements.text'),
    createdAt: ts(BASE + 5 * DAY),
  })
  db.seed(`dailyEncouragements/${uid}/inputs`, '2026-10-05', {
    sources: await enc('[{"id":"j-00000"}]', 'dailyEncouragementInputs.sources'),
    system: await enc('System prompt of the mirror', 'dailyEncouragementInputs.system'),
    user: await enc('User prompt of the mirror', 'dailyEncouragementInputs.user'),
    fallbackSlots: ['evening'],
    model: 'model-a',
    createdAt: ts(BASE + 5 * DAY),
  })
  for (const n of [1, 2, 3]) {
    db.seed(`userFacts/${uid}/facts`, `fact-${n}`, {
      category: await enc('preference', 'userFacts.category'),
      subject: await enc(`Subject ${n}`, 'userFacts.subject'),
      statement: await enc(`The user likes thing ${n}.`, 'userFacts.statement'),
      meta: await enc('{"v":1,"importance":2}', 'userFacts.meta'),
      status: 'active', origin: 'extracted', userAuthored: false, evidence: ['j-00000'],
      firstObservedAt: ts(BASE + 6 * DAY), lastConfirmedAt: ts(BASE + 7 * DAY),
      createdAt: ts(BASE + 6 * DAY), updatedAt: ts(BASE + 7 * DAY),
      model: 'model-a', promptVersion: 4,
    })
  }
  db.seed(`userFacts/${uid}/state`, 'extraction', {
    processed: ['j-00000'], failures: {}, skipped: [], learning: false, promptVersion: 4,
  })

  return {
    uid,
    dek,
    counts: {
      entry: entries, conversation: chats, message: chats * perChat,
      report: 4, memory: 3, state: 1, profile: 1, preferences: 1,
    },
    media,
    entryText,
  }
}

/** A new entry as a client would write it at `atMs`. */
export async function seedEntry(db: FakeFirestore, seeded: Seeded, id: string, text: string, atMs: number): Promise<void> {
  db.seed('journals', id, {
    userId: seeded.uid,
    type: 'text',
    title: await sealField(seeded.dek, `Title of ${id}`, 'journals.title'),
    content: await sealField(seeded.dek, text, 'journals.content'),
    createdAt: ts(atMs),
    updatedAt: ts(atMs),
    media: [],
    wordCount: 2,
    excludeFromShare: false,
  })
}

/** A new message in an existing conversation, as a client would write it at `atMs`. */
export async function seedMessage(db: FakeFirestore, seeded: Seeded, chatId: string, id: string, text: string, atMs: number): Promise<void> {
  db.seed(`chats/${chatId}/messages`, id, {
    role: 'user',
    text: await sealField(seeded.dek, text, 'messages.text'),
    createdAt: ts(atMs),
  })
  const chat = db.peek('chats', chatId)!
  db.seed('chats', chatId, { ...chat, lastMessageAt: ts(atMs) })
}
