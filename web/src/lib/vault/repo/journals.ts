// Journal entries on a vault account. Each function is the counterpart of the
// one with the same name in `lib/firestore/journals.ts`, with the session as
// its first argument. Reads go through the catalog and the segments it names;
// writes are staged in the pending operation store and committed by the sync
// engine, so a write resolves as soon as it is durable on this device.

import {
  isEntry,
  seal,
  type EntryRecord,
  type RecordDraft,
  type SealedField,
  type VaultRecord,
} from '@argo/vault'
import type { CognitiveMapGeneration, JournalEntry } from '@/lib/firestore/models'
import { wordCount } from '@/lib/wordCount'
import { applyPatch, type RecordPatch, type UpsertMutation } from '../sync/mutations'
import { liveQuery, liveTimeline, loadMore } from './live'
import type { ViewRecord } from './reader'
import { ENTRY_AAD, ENTRY_FIELD, buildTextEntryRecord, decodeEntryRecord } from './recordCodec'
import type { VaultSession } from './session'

export interface CreateTextEntryInput {
  title: string
  content: string
  /** When the user tapped Save (= entry `createdAt`); defaults to now. */
  createdAt?: Date
  /** Present only when seeded from a prompt. */
  promptText?: string
}

const USER_TEXT = [ENTRY_FIELD.title, ENTRY_FIELD.content]

function asEntry(record: ViewRecord | null | undefined): EntryRecord | null {
  return record && isEntry(record as VaultRecord) ? (record as EntryRecord) : null
}

function decode(session: VaultSession, record: EntryRecord): Promise<JournalEntry | null> {
  return session.decode(record, () => decodeEntryRecord(session.uid, record, session.dek()))
}

async function decodeAll(session: VaultSession, records: ViewRecord[]): Promise<JournalEntry[]> {
  const decoded = await Promise.all(records.map((r) => (asEntry(r) ? decode(session, asEntry(r)!) : null)))
  return decoded.filter((e): e is JournalEntry => e !== null)
}

async function requireEntry(session: VaultSession, id: string): Promise<EntryRecord> {
  const record = asEntry(await session.reader.get(id))
  if (!record) throw new Error(`journals: entry ${id} not found`)
  return record
}

/** Stage a patch of an entry. `userText` names the content fields the patch rewrites. */
async function stagePatch(
  session: VaultSession,
  record: EntryRecord,
  patch: RecordPatch,
  userText: string[] = [],
): Promise<void> {
  const baseFields: Record<string, SealedField | null> = {}
  for (const name of userText) baseFields[name] = record.fields[name] ?? null
  const mutation: UpsertMutation = {
    kind: 'upsert',
    id: record.id,
    itemType: 'entry',
    baseRev: typeof record.rev === 'number' ? record.rev : null,
    result: applyPatch(record, patch),
    patch,
    // Two devices rewriting the same text: both versions are kept.
    onDivergence: 'sibling',
    contentFields: userText,
    baseFields,
  }
  await session.engine.enqueue([mutation])
}

/**
 * Create a text entry. `id` defaults to a new UUID; the Create screen passes
 * the draft's ID. When an entry with that ID already exists (a resumed draft
 * that was saved before), only its title, content and word count are updated,
 * as the Firestore version does. Returns the entry ID.
 */
export async function createTextEntry(session: VaultSession, input: CreateTextEntryInput, id?: string): Promise<string> {
  const dek = session.dek()
  const journalId = id ?? crypto.randomUUID()
  const now = session.now()
  const existing = asEntry(await session.reader.get(journalId))
  if (existing) {
    await stagePatch(
      session,
      existing,
      {
        fields: {
          [ENTRY_FIELD.title]: await seal(dek, input.title, ENTRY_AAD.title),
          [ENTRY_FIELD.content]: await seal(dek, input.content, ENTRY_AAD.content),
        },
        set: { wordCount: wordCount(input.content), updatedAtMs: now },
        bumpGraphGeneration: true,
      },
      USER_TEXT,
    )
    return journalId
  }
  const record: RecordDraft = await buildTextEntryRecord(
    {
      id: journalId,
      title: input.title,
      content: input.content,
      createdAtMs: (input.createdAt ?? new Date(now)).getTime(),
      updatedAtMs: now,
      wordCount: wordCount(input.content),
      promptText: input.promptText,
      incarnation: crypto.randomUUID().toLowerCase(),
    },
    dek,
  )
  await session.engine.enqueue([
    {
      kind: 'upsert',
      id: journalId,
      itemType: 'entry',
      baseRev: null,
      result: record,
      patch: null,
      onDivergence: 'sibling',
      contentFields: USER_TEXT,
      baseFields: {},
    },
  ])
  return journalId
}

/**
 * Live entries, newest first, one page of 20 at a time. `uid` must be the
 * session's account. More pages are shown after `loadMoreEntries`.
 */
export function streamEntries(
  session: VaultSession,
  uid: string,
  onData: (entries: JournalEntry[]) => void,
  onError?: (e: unknown) => void,
): () => void {
  if (uid !== session.uid) {
    onError?.(new Error('journals: the stream was opened for another account'))
    return () => {}
  }
  return liveTimeline(session, 'entry', (records) => decodeAll(session, records), onData, onError)
}

/** Show one more page in every open entry stream. False when there is nothing more. */
export function loadMoreEntries(session: VaultSession): boolean {
  return loadMore(session, 'entry')
}

/** One entry, live: called now and after every change to it. `null` when missing or undecryptable. */
export function streamEntry(
  session: VaultSession,
  id: string,
  onData: (entry: JournalEntry | null) => void,
  onError?: (e: unknown) => void,
): () => void {
  return liveQuery(session, () => getEntry(session, id), onData, onError, (ids) => ids.includes(id))
}

/** Fetch and decode a single entry; `null` if missing or it fails to decrypt. */
export async function getEntry(session: VaultSession, id: string): Promise<JournalEntry | null> {
  const record = asEntry(await session.reader.get(id))
  return record ? decode(session, record) : null
}

/** Several entries by ID in one catalog call. Missing ones are left out. */
export async function getEntries(session: VaultSession, ids: string[]): Promise<JournalEntry[]> {
  const records = await session.reader.getMany(ids)
  return decodeAll(session, [...records.values()])
}

/** Update an entry's body text, word count and `contentEditedAt`. */
export async function updateContent(
  session: VaultSession,
  id: string,
  content: string,
  contentEditedAt?: Date,
): Promise<void> {
  const record = await requireEntry(session, id)
  const now = session.now()
  await stagePatch(
    session,
    record,
    {
      fields: { [ENTRY_FIELD.content]: await seal(session.dek(), content, ENTRY_AAD.content) },
      set: { wordCount: wordCount(content), updatedAtMs: now },
      meta: { contentEditedAtMs: (contentEditedAt ?? new Date(now)).getTime() },
      bumpGraphGeneration: true,
    },
    [ENTRY_FIELD.content],
  )
}

/**
 * Write only the cognitive map. Generation is asynchronous, so the entry may
 * have been deleted meanwhile: a deleted entry is never brought back.
 */
export async function updateCognitiveMap(
  session: VaultSession,
  id: string,
  generation: CognitiveMapGeneration,
): Promise<void> {
  const record = await requireEntry(session, id)
  await stagePatch(session, record, {
    fields: {
      [ENTRY_FIELD.cognitiveMap]: await seal(session.dek(), JSON.stringify(generation.map), ENTRY_AAD.cognitiveMap),
    },
    meta: {
      cognitiveMap: {
        generatedAtMs: generation.generatedAt.getTime(),
        model: generation.model,
        version: generation.version,
      },
    },
  })
}

/**
 * Apply a title and content edit and append an edit history record.
 * `contentEditedAt` is set only when the content changed.
 */
export async function applyEntryEdit(
  session: VaultSession,
  id: string,
  title: string,
  content: string,
  editFields: string[],
  contentEditedAt?: Date,
): Promise<void> {
  const record = await requireEntry(session, id)
  const dek = session.dek()
  const now = session.now()
  await stagePatch(
    session,
    record,
    {
      fields: {
        [ENTRY_FIELD.title]: await seal(dek, title, ENTRY_AAD.title),
        [ENTRY_FIELD.content]: await seal(dek, content, ENTRY_AAD.content),
      },
      set: { wordCount: wordCount(content), updatedAtMs: now },
      ...(contentEditedAt ? { meta: { contentEditedAtMs: contentEditedAt.getTime() } } : {}),
      appendEditHistory: { editedAtMs: now, fields: editFields },
      bumpGraphGeneration: true,
    },
    USER_TEXT,
  )
}

/** Toggle whether an entry is excluded from share and report generation. */
export async function setExcludeFromShare(session: VaultSession, id: string, value: boolean): Promise<void> {
  const record = await requireEntry(session, id)
  await stagePatch(session, record, { set: { excludeFromShare: value } })
}

/**
 * Delete an entry: a tombstone that names the media it releases. The stored
 * media objects are removed by a separate collection step, not here.
 */
export async function deleteEntry(session: VaultSession, id: string): Promise<void> {
  await session.engine.enqueue([{ kind: 'delete', id, itemType: 'entry', deletedAtMs: session.now() }])
}
