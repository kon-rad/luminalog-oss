import { openDB, type DBSchema, type IDBPDatabase } from 'idb'

// IndexedDB draft store — port of iOS `DraftEntry`/`DraftStore`
// (`ios/Argo/Core/Models/DraftEntry.swift`,
// `ios/Argo/Core/Persistence/DraftStore.swift`). A draft is a
// locally-persisted in-progress journal entry: it lives only between the
// start of composition and the moment the user taps Save (after which the
// entry is durable in the vault). M2 is text-only; `attachments` stays in
// the shape for parity with iOS but is always `[]` until M4 wires media.
//
// Epochs are SECONDS since 1970 (matches iOS `Double` epoch), not JS
// milliseconds — callers must divide `Date.now()` by 1000.

export type DraftAttachmentKind = 'photo' | 'video' | 'audio'

export interface DraftAttachment {
  id: string
  kind: DraftAttachmentKind
  fileName: string
  durationSec?: number
  pixelWidth?: number
  pixelHeight?: number
  order: number
}

export interface DraftEntry {
  draftId: string
  text: string
  promptText?: string
  createdAtEpoch: number
  updatedAtEpoch: number
  attachments: DraftAttachment[]
}

interface DraftsDB extends DBSchema {
  drafts: {
    key: string
    value: DraftEntry
  }
}

const STORE_NAME = 'drafts'

// Unscoped legacy drafts have no proof of ownership. Leave them untouched.
function getDB(uid: string): Promise<IDBPDatabase<DraftsDB>> {
  if (!uid) throw new Error('draftStore: missing owner')
  if (typeof indexedDB === 'undefined') {
    throw new Error('draftStore: indexedDB is unavailable (this module is client-only)')
  }
  return openDB<DraftsDB>('argo-drafts:' + uid, 1, {
    upgrade(db) {
      db.createObjectStore(STORE_NAME, { keyPath: 'draftId' })
    },
  })
}

async function withDrafts<T>(uid: string, action: (db: IDBPDatabase<DraftsDB>) => Promise<T>) {
  const db = await getDB(uid)
  try {
    return await action(db)
  } finally {
    db.close()
  }
}

function assertDraftId(draftId: string): void {
  if (!draftId) throw new Error('draftStore: draftId must not be empty')
}

/** Upsert a draft. Caller is responsible for setting `updatedAtEpoch`. */
export async function putDraft(uid: string, draft: DraftEntry): Promise<void> {
  assertDraftId(draft.draftId)
  await withDrafts(uid, db => db.put(STORE_NAME, draft))
}

export async function getDraft(uid: string, draftId: string): Promise<DraftEntry | undefined> {
  assertDraftId(draftId)
  return withDrafts(uid, db => db.get(STORE_NAME, draftId))
}

/** All drafts, newest (by `updatedAtEpoch`) first. */
export async function listDrafts(uid: string): Promise<DraftEntry[]> {
  const all = await withDrafts(uid, db => db.getAll(STORE_NAME))
  return all.sort((a, b) => b.updatedAtEpoch - a.updatedAtEpoch)
}

export async function deleteDraft(uid: string, draftId: string): Promise<void> {
  assertDraftId(draftId)
  await withDrafts(uid, db => db.delete(STORE_NAME, draftId))
}

/** True when the draft has nothing worth keeping (used to prune empties). */
export function isDraftEmpty(draft: DraftEntry): boolean {
  return draft.text.trim().length === 0 && draft.attachments.length === 0
}

/**
 * What the autosave debounce calls: prune empties instead of persisting
 * them, otherwise upsert. Matches the iOS "delete-on-save"/prune-empty
 * lifecycle described in the design spec §9.
 */
export async function saveOrPruneDraft(uid: string, draft: DraftEntry): Promise<void> {
  if (isDraftEmpty(draft)) {
    await deleteDraft(uid, draft.draftId)
  } else {
    await putDraft(uid, draft)
  }
}

export function newDraftId(): string {
  return crypto.randomUUID()
}
