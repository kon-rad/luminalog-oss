// Journal entries on a vault account. Each function is the counterpart of the
// one with the same name in `lib/firestore/journals.ts`, with the session as
// its first argument. Reads go through the catalog and the segments it names;
// writes are staged in the pending operation store and committed by the sync
// engine, so a write resolves as soon as it is durable on this device.

import {
  isEntry, packDocument, documentExtensions, encryptLLM1, sha256Hex, entryGraph, open,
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

/**
 * Keep the search index in step with a staged change, once it is committed.
 * Never part of the save: nothing here is awaited by the caller or can fail it.
 * What is indexed is the committed text read back from the vault, so an edit
 * that lost to a delete indexes nothing, and an edit kept as a conflict copy
 * is indexed under the copy's own ID. An operation that commits in a later
 * session (the tab closed first) is not indexed by this device.
 */
function indexAfterCommit(session: VaultSession, operationId: string, id: string): void {
  const index = session.searchIndex
  if (!index) return
  void (async () => {
    const notes = await session.engine.whenCommitted(operationId)
    if (!notes) return
    const copies = notes.filter((n) => n.itemType === 'entry' && n.newItemId).map((n) => n.newItemId!)
    for (const entryId of new Set([id, ...copies])) {
      if (session.disposed) return
      const record = asEntry(await session.reader.get(entryId))
      if (!record || !Number.isSafeInteger(record.rev)) continue
      const entry = await decode(session, record)
      if (entry && !session.disposed) await index.index(entryId, entry.content, entry.createdAt, record.rev)
    }
  })().catch(() => {})
}

/** Remove a deleted entry from the search index, once the delete is committed. */
function unindexAfterCommit(session: VaultSession, operationId: string, id: string): void {
  const index = session.searchIndex
  if (!index) return
  void (async () => {
    if ((await session.engine.whenCommitted(operationId)) && !session.disposed) await index.remove(id)
  })().catch(() => {})
}

/**
 * Stage a patch of an entry. `userText` names the content fields the patch
 * rewrites. Returns the operation ID.
 */
async function stagePatch(
  session: VaultSession,
  record: EntryRecord,
  patch: RecordPatch,
  userText: string[] = [],
  objects?: { key: string; bytes: Uint8Array }[],
): Promise<string> {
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
  return session.engine.enqueue([mutation], objects)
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
  const existing = id ? asEntry(await session.reader.get(journalId)) : null
  if (existing) {
    const operationId = await stagePatch(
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
    indexAfterCommit(session, operationId, journalId)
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
  const operationId = await session.engine.enqueue([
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
  indexAfterCommit(session, operationId, journalId)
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
  const operationId = await stagePatch(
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
  indexAfterCommit(session, operationId, id)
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
  const operationId = await stagePatch(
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
  // As the Firestore module: only an edit that changed the content is indexed again.
  if (contentEditedAt) indexAfterCommit(session, operationId, id)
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
  const operationId = await session.engine.enqueue([
    { kind: 'delete', id, itemType: 'entry', deletedAtMs: session.now() },
  ])
  unindexAfterCommit(session, operationId, id)
}

export async function connectionOptions(session: VaultSession, id: string) {
  const entries = (await session.reader.listType('entry')).map(asEntry).filter((v): v is EntryRecord => !!v)
  const graph = entryGraph(entries)
  const current = entries.find(e => e.id === id)
  if (!current) throw new Error('Missing entry')
  const names = current.meta?.files as Record<string, { name: SealedField; mime: string }> | undefined
  const files = await Promise.all(current.attachments.map(async a => {
    const label = names?.[a.ref]?.name
    return { ref: a.ref, kind: a.kind, name: label ? await open(session.dek(), label) : a.kind }
  }))
  const options = await Promise.all(entries.filter(e => e.id !== id).map(async e => ({
    id: e.id, linked: graph.get(id)!.has(e.id),
    title: (e.fields.title && await open(session.dek(), e.fields.title)) || new Date(e.createdAtMs).toLocaleString(),
  })))
  return { files, options }
}

export async function connectEntry(session: VaultSession, id: string, targets: string[], files: File[]) {
  const addLinks = []
  for (const target of new Set(targets)) {
    if (target === id) continue
    await requireEntry(session, target)
    addLinks.push({ id: target, rel: 'related' })
  }
  const addFiles = []
  const objects = []
  for (const file of files) {
    const document = documentExtensions.includes(file.name.split('.').pop()!.toLowerCase())
    const kind = document ? 'document' : file.type.split('/')[0]
    const mime = file.type || 'application/octet-stream'
    if (!['image', 'audio', 'video', 'document'].includes(kind) || !file.size || !/^[\w.+-]+\/[\w.+-]+$/.test(mime))
      throw new Error('Unsupported file')
    const data = new Uint8Array(await file.arrayBuffer())
    const bytes = await encryptLLM1(session.dek(), document ? packDocument(file.name, data) : data)
    const token = crypto.randomUUID().replaceAll('-', '')
    const ref = 'vault/objects/' + token.slice(0, 2) + '/' + token
    objects.push({ key: ref, bytes })
    addFiles.push({ name: await seal(session.dek(), file.name.replace(/[\\/\x00-\x1f]/g, '_'), 'attachment.name.' + token), mime, attachment: {
      kind, role: 'original', ref, cipher: 'LLM1' as const, sha256: await sha256Hex(bytes),
      bytes: bytes.length, durationSec: null, width: null, height: null, thumbnailRef: null,
    } })
  }
  if (!addLinks.length && !addFiles.length) return
  const record = await requireEntry(session, id)
  await stagePatch(session, record, { addLinks, addFiles, set: { updatedAtMs: session.now() } }, [], objects)
}
