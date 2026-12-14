// The top-level `journals/{journalId}` repository — web port of iOS
// `Core/Persistence/FirestoreJournalRepository.swift` (design §6). Handles the
// exact text-entry create mapping, the live decrypted entry stream, targeted
// content/edit updates, exclude-from-share, delete, and the fire-and-forget
// search index update after each of them. Every read/write filters on the
// caller's own `uid` (via `auth.currentUser`): no cross-tenant access, and no
// external caller can pass a different uid in.

import {
  arrayUnion,
  collection,
  doc,
  getDoc,
  increment,
  onSnapshot,
  orderBy,
  query,
  serverTimestamp,
  Timestamp,
  updateDoc,
  where,
  writeBatch,
  type DocumentData,
} from 'firebase/firestore'
import { auth, db } from '@/lib/firebase'
import { AAD } from '@/lib/crypto/aad'
import { encryptField } from '@/lib/crypto/envelope'
import { getCachedDEK } from '@/lib/crypto/dek'
import { decodeEntry, encodeCognitiveMap, encodeTextEntryCreate, tsToDate } from '@/lib/firestore/codec'
import { indexEntryChunks, removeEntryChunks } from '@/lib/search/chunkIndex'
import { journalRegistryRef, newGraphSourceIncarnation } from '@/lib/firestore/graphSourceRegistry'
import { wordCount } from '@/lib/wordCount'
import type { CognitiveMapGeneration, JournalEntry } from '@/lib/firestore/models'

const COLLECTION = 'journals'

const requireUser = () => {
  const user = auth.currentUser
  if (!user) throw new Error('journals: no signed-in user')
  return user
}

// The DEK is installed by the key-unlock gate before any authenticated route
// renders, so a missing key here is a programming error, not a state to
// recover from. Reject rather than return empty: silence is precisely the
// failure mode this subsystem exists to eliminate. Kept async so the
// streaming call sites can keep their existing `.then(...).catch(...)` shape,
// where a missing key arrives as a rejection their catch already handles.
const requireDEK = async (): Promise<CryptoKey> => {
  const dek = getCachedDEK()
  if (!dek) throw new Error('requireDEK: no encryption key loaded')
  return dek
}

export interface CreateTextEntryInput {
  title: string
  content: string
  /** When the user tapped Save (= entry `createdAt`); defaults to now. */
  createdAt?: Date
  /** Present only when seeded from a prompt. */
  promptText?: string
}

/**
 * Create a text `journals/{journalId}` document with the EXACT create mapping
 * (design §6): a single `setDoc` whose `title`/`content` are encrypted
 * envelopes, `vector` starts `{status:'pending',chunkCount:0}`, and
 * `excludeFromShare` is always written `false`. `id` defaults to a fresh
 * `crypto.randomUUID()` but the caller may pass one (the Create screen reuses
 * the draft's id, matching iOS). Returns the entry id.
 *
 * The passed-in `id` may collide with an already-saved entry (e.g. a stale
 * resumed draft whose id matches a doc that was already saved and has since
 * been server-enriched with `vector`/`summary`/`insights`/`prompts`). A bare
 * `setDoc` would clobber that whole map. So: if the doc already exists, this
 * degrades to a targeted `updateDoc` of just the user-owned fields
 * (title/content/wordCount/updatedAt), leaving server-owned fields intact.
 */
// Fire-and-forget on-device semantic (re)index. Dynamically imports the
// coordinator so the heavy embedder stack (onnxruntime-web + transformers) stays
// out of the main journal bundle and only loads when a write actually happens.
// Never blocks or throws: indexing failures must not affect saving.
// Two indexes are kept: the per-entry encrypted vector blob (on-device
// embedding) and the server chunk index that Search and chat retrieval query.
function fireIndex(entryId: string, content: string, createdAt: () => Date | undefined | Promise<Date | undefined>): void {
  // Resolved inside a promise chain so a failed date lookup cannot throw here.
  void indexEntryChunks(entryId, content, Promise.resolve().then(createdAt).catch(() => undefined))
  void import('@/lib/vectors/coordinator-singleton').then((m) => m.indexEntrySafe(entryId, content)).catch(() => {})
}
function fireRemove(entryId: string): void {
  void removeEntryChunks(entryId)
  void import('@/lib/vectors/coordinator-singleton').then((m) => m.removeEntrySafe(entryId)).catch(() => {})
}

/** The entry's stored creation date, for an edit that does not carry it. */
const storedCreatedAt = async (id: string): Promise<Date | undefined> => {
  try {
    return tsToDate((await getDoc(doc(db, COLLECTION, id))).data()?.createdAt)
  } catch {
    return undefined
  }
}

export const createTextEntry = async (
  input: CreateTextEntryInput,
  id?: string,
): Promise<string> => {
  const user = requireUser()
  const dek = await requireDEK()
  const journalId = id ?? crypto.randomUUID()
  const now = new Date()
  const ref = doc(db, COLLECTION, journalId)
  const registryRef = journalRegistryRef(db, user.uid, journalId)

  const existing = await getDoc(ref)
  if (existing.exists()) {
    const batch = writeBatch(db)
    batch.update(ref, {
      title: await encryptField(dek, input.title, AAD.journalsTitle),
      content: await encryptField(dek, input.content, AAD.journalsContent),
      graphSourceGeneration: increment(1),
      wordCount: wordCount(input.content),
      updatedAt: serverTimestamp(),
    })
    batch.update(registryRef, { generation: increment(1), deleted: false })
    await batch.commit()
    fireIndex(journalId, input.content, () => tsToDate(existing.data()?.createdAt) ?? input.createdAt ?? now)
    return journalId
  }

  const incarnation = newGraphSourceIncarnation()
  const map = await encodeTextEntryCreate(
    {
      userId: user.uid,
      title: input.title,
      content: input.content,
      createdAt: input.createdAt ?? now,
      updatedAt: now,
      wordCount: wordCount(input.content),
      promptText: input.promptText,
    },
    dek,
  )

  const batch = writeBatch(db)
  batch.set(ref, {
    ...map,
    graphSourceIncarnation: incarnation,
    graphSourceGeneration: 1,
  })
  batch.set(registryRef, { incarnation, generation: 1, deleted: false })
  await batch.commit()
  fireIndex(journalId, input.content, () => input.createdAt ?? now)
  return journalId
}

/**
 * Live-stream the decoded entries for `uid`, newest first
 * (`where('userId','==',uid).orderBy('createdAt','desc')` — requires the
 * composite index from design §6). Each snapshot decodes every doc with the
 * cached DEK (bootstrapping it if needed); entries whose required fields fail
 * to decrypt are DROPPED (fail-closed, matches `decodeEntry`). Returns the
 * unsubscribe function.
 */
export const streamEntries = (
  uid: string,
  onData: (entries: JournalEntry[]) => void,
  onError?: (e: unknown) => void,
): (() => void) => {
  const q = query(
    collection(db, COLLECTION),
    where('userId', '==', uid),
    orderBy('createdAt', 'desc'),
  )

  // Two rapid snapshots can have their (async) decodes settle out of order;
  // a monotonic sequence number lets us drop a decode that resolves after a
  // NEWER snapshot's decode has already delivered `onData`, so an older
  // result can never clobber a newer one.
  let latestSeq = 0

  return onSnapshot(
    q,
    (snap) => {
      const seq = ++latestSeq
      requireDEK()
        .then(async (dek) => {
          const decoded = await Promise.all(
            snap.docs.map((d) => decodeEntry(d.id, d.data() as DocumentData, dek)),
          )
          if (seq !== latestSeq) return
          onData(decoded.filter((e): e is JournalEntry => e !== null))
        })
        .catch((err) => {
          console.warn(`[journals] failed to decode stream for uid=${uid}:`, String(err))
          onError?.(err)
        })
    },
    (err) => {
      console.warn(`[journals] snapshot listener error (uid=${uid}):`, String(err))
      onError?.(err)
    },
  )
}

/** Fetch and decode a single entry; `null` if missing or fails to decrypt. */
export const getEntry = async (id: string): Promise<JournalEntry | null> => {
  const dek = await requireDEK()
  const snap = await getDoc(doc(db, COLLECTION, id))
  if (!snap.exists()) return null
  return decodeEntry(id, snap.data() as DocumentData, dek)
}

/**
 * Fetch and decode a known set of entries by id, a bounded batch at a time.
 * Used to resolve search hits: it reads exactly the referenced documents and
 * never lists the library. An id that is missing, unreadable or fails to
 * decrypt is left out of the result.
 */
export const getEntriesByIds = async (ids: string[], batchSize = 10): Promise<Map<string, JournalEntry>> => {
  const dek = await requireDEK()
  const unique = Array.from(new Set(ids.filter((id) => id && !id.includes('/'))))
  const found = new Map<string, JournalEntry>()
  for (let i = 0; i < unique.length; i += batchSize) {
    const batch = unique.slice(i, i + batchSize)
    const entries = await Promise.all(batch.map(async (id) => {
      try {
        const snap = await getDoc(doc(db, COLLECTION, id))
        if (!snap.exists()) return null
        return await decodeEntry(id, snap.data() as DocumentData, dek)
      } catch {
        return null
      }
    }))
    for (const entry of entries) if (entry) found.set(entry.id, entry)
  }
  return found
}

/**
 * Update an entry's body text (design §6 "Update content"): encrypts
 * `content`, recomputes `wordCount`, stamps `contentEditedAt` with a client
 * `Timestamp`, and writes `updatedAt` as a SERVER timestamp (client ts on
 * create, server ts on edit — faithfully reproduces iOS).
 */
export const updateContent = async (
  id: string,
  content: string,
  contentEditedAt?: Date,
): Promise<void> => {
  const user = requireUser()
  const dek = await requireDEK()
  const batch = writeBatch(db)
  batch.update(doc(db, COLLECTION, id), {
    content: await encryptField(dek, content, AAD.journalsContent),
    graphSourceGeneration: increment(1),
    wordCount: wordCount(content),
    contentEditedAt: Timestamp.fromDate(contentEditedAt ?? new Date()),
    updatedAt: serverTimestamp(),
  })
  batch.update(journalRegistryRef(db, user.uid, id), {
    generation: increment(1),
    deleted: false,
  })
  await batch.commit()
  fireIndex(id, content, () => storedCreatedAt(id))
}

/**
 * Writes ONLY the cognitive map field.
 *
 * `updateDoc` (unlike `setDoc`) never resurrects a deleted document, which matters
 * because generation is asynchronous and the entry can be deleted while a map is in
 * flight. Mirrors the iOS `updateCognitiveMap`.
 */
export const updateCognitiveMap = async (
  id: string,
  generation: CognitiveMapGeneration,
): Promise<void> => {
  const dek = await requireDEK()
  await updateDoc(doc(db, COLLECTION, id), {
    cognitiveMap: await encodeCognitiveMap(generation, dek),
  })
}

/**
 * Apply a full title+content edit, appending an `editHistory` record (which
 * fields changed) via `arrayUnion`. `updatedAt` is a server timestamp.
 *
 * `contentEditedAt` is set ONLY when the content changed (pass `undefined` for
 * a title-only edit, so the summary is NOT flagged stale) — parity with the
 * iOS `JournalRepository.applyEntryEdit` contract.
 */
export const applyEntryEdit = async (
  id: string,
  title: string,
  content: string,
  editFields: string[],
  contentEditedAt?: Date,
): Promise<void> => {
  const user = requireUser()
  const dek = await requireDEK()
  const patch: Record<string, unknown> = {
    title: await encryptField(dek, title, AAD.journalsTitle),
    content: await encryptField(dek, content, AAD.journalsContent),
    graphSourceGeneration: increment(1),
    wordCount: wordCount(content),
    updatedAt: serverTimestamp(),
    editHistory: arrayUnion({ editedAt: Timestamp.now(), fields: editFields }),
  }
  if (contentEditedAt) patch.contentEditedAt = Timestamp.fromDate(contentEditedAt)
  const batch = writeBatch(db)
  batch.update(doc(db, COLLECTION, id), patch)
  batch.update(journalRegistryRef(db, user.uid, id), {
    generation: increment(1),
    deleted: false,
  })
  await batch.commit()
  // Re-embed only when the content changed (contentEditedAt is set iff so).
  if (contentEditedAt) fireIndex(id, content, () => storedCreatedAt(id))
}

/** Toggle whether an entry is excluded from share/report generation. */
export const setExcludeFromShare = async (id: string, value: boolean): Promise<void> => {
  await updateDoc(doc(db, COLLECTION, id), { excludeFromShare: value })
}

/**
 * Delete an entry, then purge its search chunks and vector blob in the
 * background. A failed purge never fails the delete.
 */
export const deleteEntry = async (id: string): Promise<void> => {
  const user = requireUser()
  const batch = writeBatch(db)
  batch.delete(doc(db, COLLECTION, id))
  batch.update(journalRegistryRef(db, user.uid, id), {
    generation: increment(1),
    deleted: true,
  })
  await batch.commit()
  fireRemove(id)
}
