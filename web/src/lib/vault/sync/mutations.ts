// What a pending operation holds, and how it is placed on top of a vault head
// that moved since the edit was made.
//
// An operation is a list of mutations. Every value in a mutation is already
// sealed with the data key, so the pending store never holds plaintext. A
// mutation describes the edit (a patch, a deletion, new messages) and not only
// the resulting record, because the record it is finally written as depends on
// what the other devices committed in the meantime:
//
//   (a) item untouched remotely      -> the edit is applied to the head record
//   (b) item deleted remotely        -> a user edit is kept as a new item linked
//                                       "recoveredFrom"; the deletion stands
//   (c) both sides edited the text   -> the remote record keeps the ID, the local
//                                       version becomes a sibling linked "conflictOf"
//   (d) message batches              -> merged by message ID, ordered by time then ID
//
// Planning is pure and repeatable: the same operation on the same head yields
// the same records, including the IDs of siblings, so a retry after a lost
// response writes the same revision again instead of a second one.

import {
  MESSAGES_PER_BATCH,
  isConversation,
  isMessages,
  isTombstone,
  isValidRef,
  mediaRefs,
  messagesBatchId,
  sha256Hex,
  utf8,
  type ConversationRecord,
  type Attachment,
  type ItemLink,
  type Message,
  type MessagesRecord,
  type RecordDraft,
  type SealedField,
  type VaultRecord,
  type VaultState,
} from '@argo/vault'

/** A declarative change to one record. Applied to whatever the head holds for the item. */
export interface RecordPatch {
  addLinks?: ItemLink[]
  addFiles?: { attachment: Attachment; name: SealedField; mime: string }[]
  /** Sealed fields to set. `null` removes the field. */
  fields?: Record<string, SealedField | null>
  /** Replaces the ordered prompt list of an entry. */
  prompts?: SealedField[]
  /** Replaces named sealed lists of a profile, preferences, report or memory record. */
  lists?: Record<string, SealedField[]>
  /** Shallow-merged into `meta`. */
  meta?: Record<string, unknown>
  /** Top-level plaintext properties, for example `wordCount` or `excludeFromShare`. */
  set?: Record<string, unknown>
  /** Appended to `meta.editHistory` of an entry. */
  appendEditHistory?: { editedAtMs: number; fields: string[] }
  /** Adds one to `graph.generation` of an entry. */
  bumpGraphGeneration?: boolean
}

export interface UpsertMutation {
  kind: 'upsert'
  id: string
  /** The record type (`t`). */
  itemType: string
  /** Revision of the record this edit was made on, or null when the item did not exist. */
  baseRev: number | null
  /** The whole record as the editing device saw it after the edit. Used for creates, siblings and recovered copies. */
  result: RecordDraft
  /** The edit alone. Null for a create or a whole-record replacement. */
  patch: RecordPatch | null
  /** What to do when the same content fields changed remotely. */
  onDivergence: 'sibling' | 'overwrite' | 'drop'
  /** Field names whose remote change makes the edit divergent (user-written text). */
  contentFields: string[]
  /** The sealed value of each content field before the edit, or null when it was absent. */
  baseFields: Record<string, SealedField | null>
}

export interface DeleteMutation {
  kind: 'delete'
  id: string
  itemType: string
  deletedAtMs: number
}

export interface AppendMessagesMutation {
  kind: 'appendMessages'
  conversationId: string
  messages: Message[]
  /** Write only when the conversation holds no message yet (the opening turn). */
  onlyIfEmpty?: boolean
}

export type Mutation = UpsertMutation | DeleteMutation | AppendMessagesMutation

export interface ConflictNote {
  kind: 'sibling' | 'recovered' | 'dropped'
  /** The item the edit was aimed at. */
  itemId: string
  itemType: string
  /** The new item that holds the local version, for `sibling` and `recovered`. */
  newItemId?: string
  reason: 'both-edited' | 'deleted-remotely' | 'already-present' | 'nothing-to-delete'
}

export interface RebasePlan {
  /** Records to commit. Empty when the head already holds everything the operation wanted. */
  records: RecordDraft[]
  notes: ConflictNote[]
}

// ---------------------------------------------------------------- helpers

type Draft = RecordDraft & { rev?: number }

function clone<T>(value: T): T {
  return JSON.parse(JSON.stringify(value)) as T
}

function strip(record: VaultRecord | Draft): RecordDraft {
  const copy = clone(record) as Record<string, unknown>
  delete copy.rev
  delete copy.undelete
  return copy as unknown as RecordDraft
}

export function sameSealed(a: SealedField | null | undefined, b: SealedField | null | undefined): boolean {
  if (!a || !b) return !a && !b
  return a.aad === b.aad && a.env.iv === b.env.iv && a.env.ct === b.env.ct && a.env.tag === b.env.tag
}

/** A version 4 shaped UUID derived from text: stable for the same input, so a replan repeats it. */
export async function derivedUuid(input: string): Promise<string> {
  const h = await sha256Hex(utf8(input))
  const variant = ((parseInt(h[16]!, 16) & 0x3) | 0x8).toString(16)
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-4${h.slice(13, 16)}-${variant}${h.slice(17, 20)}-${h.slice(20, 32)}`
}

/** Apply a patch to a record. Unknown properties of the record are kept. */
export function applyPatch(record: VaultRecord | RecordDraft, patch: RecordPatch): RecordDraft {
  const next = strip(record as VaultRecord) as unknown as Record<string, unknown>
  if (patch.addLinks) {
    const links = [...((next.links as ItemLink[]) ?? [])]
    for (const link of patch.addLinks)
      if (!links.some(v => v.id === link.id && v.rel === link.rel)) links.push(link)
    next.links = links
  }
  if (patch.addFiles) {
    const attachments = [...((next.attachments as Attachment[]) ?? [])]
    const meta = (next.meta ?? {}) as Record<string, unknown>
    const files = { ...((meta.files ?? {}) as Record<string, unknown>) }
    for (const { attachment, name, mime } of patch.addFiles) {
      if (!attachments.some(a => a.ref === attachment.ref)) attachments.push(attachment)
      files[attachment.ref] = { name, mime }
    }
    next.attachments = attachments
    next.meta = { ...meta, files }
  }
  if (patch.fields) {
    const fields = { ...((next.fields as Record<string, SealedField>) ?? {}) }
    for (const [name, value] of Object.entries(patch.fields)) {
      if (value === null) delete fields[name]
      else fields[name] = value
    }
    next.fields = fields
  }
  if (patch.prompts) next.prompts = patch.prompts
  if (patch.lists) next.lists = { ...((next.lists as Record<string, SealedField[]>) ?? {}), ...patch.lists }
  if (patch.meta) next.meta = { ...((next.meta as Record<string, unknown>) ?? {}), ...patch.meta }
  if (patch.appendEditHistory) {
    const meta = { ...((next.meta as Record<string, unknown>) ?? {}) }
    const history = Array.isArray(meta.editHistory) ? [...meta.editHistory] : []
    const entry = patch.appendEditHistory
    const present = history.some(
      (h) => (h as { editedAtMs?: unknown }).editedAtMs === entry.editedAtMs && JSON.stringify((h as { fields?: unknown }).fields) === JSON.stringify(entry.fields),
    )
    if (!present) history.push(entry)
    meta.editHistory = history
    next.meta = meta
  }
  if (patch.set) Object.assign(next, patch.set)
  if (patch.bumpGraphGeneration) {
    const graph = next.graph as { incarnation: string; generation: number } | null | undefined
    if (graph) next.graph = { incarnation: graph.incarnation, generation: graph.generation + 1 }
  }
  return next as unknown as RecordDraft
}

function withLink(record: RecordDraft, id: string, link: ItemLink): RecordDraft {
  const next = clone(record) as unknown as Record<string, unknown>
  next.id = id
  const links = Array.isArray(next.links) ? (next.links as ItemLink[]) : []
  next.links = [...links.filter((l) => !(l.rel === link.rel && l.id === link.id)), link]
  return next as unknown as RecordDraft
}

function byTimeThenId(a: Message, b: Message): number {
  return a.atMs - b.atMs || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0)
}

// ---------------------------------------------------------------- planning

interface Working {
  /** Head records, overlaid with what this plan already decided. */
  latest: Map<string, VaultRecord | Draft>
  out: Map<string, RecordDraft>
  notes: ConflictNote[]
  operationId: string
  headRevision: number
}

function put(w: Working, record: RecordDraft): void {
  w.out.set(record.id, record)
  w.latest.set(record.id, { ...(record as Draft), rev: w.headRevision + 1 })
}

function revOf(record: VaultRecord | Draft): number {
  return typeof record.rev === 'number' ? record.rev : 0
}

async function planUpsert(w: Working, m: UpsertMutation): Promise<void> {
  const held = w.latest.get(m.id)
  // Profile corrections apply only to the original revision. Never recreate a deleted memory.
  if (m.onDivergence === 'drop' && (!held || m.baseRev === null || revOf(held) !== m.baseRev)) {
    w.notes.push({ kind: 'dropped', itemId: m.id, itemType: m.itemType, reason: held ? 'both-edited' : 'deleted-remotely' })
    return
  }
  const userText = m.onDivergence === 'sibling' && m.contentFields.length > 0

  const preserveEdit = userText || Boolean(m.patch?.addFiles?.length || m.patch?.addLinks?.length)
  const asNewItem = async (rel: 'conflictOf' | 'recoveredFrom', kind: 'sibling' | 'recovered') => {
    const newId = await derivedUuid(`${w.operationId}|${m.id}|${rel}`)
    let copy = withLink(m.result, newId, { rel, id: m.id })
    if (copy.t === 'entry' && copy.graph) {
      copy = { ...copy, graph: { incarnation: await derivedUuid(`${w.operationId}|${m.id}|${rel}|graph`), generation: 1 } }
    }
    put(w, copy)
    w.notes.push({
      kind,
      itemId: m.id,
      itemType: m.itemType,
      newItemId: newId,
      reason: kind === 'sibling' ? 'both-edited' : 'deleted-remotely',
    })
  }

  if (!held) {
    put(w, strip(m.result as Draft))
    return
  }
  if (isTombstone(held as VaultRecord)) {
    // Never undelete silently. Keep user edits, including newly queued media, in a separate item.
    if (preserveEdit) await asNewItem('recoveredFrom', 'recovered')
    else w.notes.push({ kind: 'dropped', itemId: m.id, itemType: m.itemType, reason: 'deleted-remotely' })
    return
  }
  if (held.t !== m.itemType) {
    if (preserveEdit) await asNewItem('conflictOf', 'sibling')
    else w.notes.push({ kind: 'dropped', itemId: m.id, itemType: m.itemType, reason: 'both-edited' })
    return
  }
  const untouched = m.baseRev !== null && revOf(held) === m.baseRev
  if (!untouched && userText) {
    const fields = ((held as { fields?: Record<string, SealedField> }).fields ?? {}) as Record<string, SealedField>
    const alreadyApplied = m.contentFields.every((name) =>
      sameSealed(fields[name], (m.result as { fields?: Record<string, SealedField> }).fields?.[name]),
    )
    if (alreadyApplied && !m.patch) return
    const divergent =
      !alreadyApplied && m.contentFields.some((name) => !sameSealed(fields[name], m.baseFields[name] ?? null))
    if (divergent) {
      await asNewItem('conflictOf', 'sibling')
      return
    }
  }
  put(w, m.patch ? applyPatch(held, m.patch) : strip(m.result as Draft))
}

function planDelete(w: Working, m: DeleteMutation): void {
  const held = w.latest.get(m.id)
  if (!held || isTombstone(held as VaultRecord)) {
    w.notes.push({ kind: 'dropped', itemId: m.id, itemType: m.itemType, reason: 'nothing-to-delete' })
    return
  }
  const tombstone = (id: string, itemType: string, refs: string[]): RecordDraft => ({
    t: 'tombstone',
    id,
    itemType,
    deletedAtMs: m.deletedAtMs,
    releasedRefs: [...new Set(refs)].filter(isValidRef),
  })
  put(w, tombstone(m.id, held.t, mediaRefs(held as VaultRecord).map((r) => r.ref)))
  if (isConversation(held as VaultRecord)) {
    // A deleted conversation takes its message batches and chunk map with it.
    for (const record of [...w.latest.values()]) {
      if (isTombstone(record as VaultRecord)) continue
      if ((record as { conversationId?: unknown }).conversationId !== m.id) continue
      if (record.t === 'messages' || record.t === 'chunkmap') put(w, tombstone(record.id, record.t, []))
    }
  }
}

function liveBatches(w: Working, conversationId: string, batchCount: number): MessagesRecord[] {
  const out: MessagesRecord[] = []
  for (let batch = 0; batch < batchCount; batch++) {
    const record = w.latest.get(messagesBatchId(conversationId, batch))
    if (record && isMessages(record as VaultRecord)) out.push(record as MessagesRecord)
  }
  return out
}

async function planAppend(w: Working, m: AppendMessagesMutation): Promise<void> {
  if (m.messages.length === 0) return
  const held = w.latest.get(m.conversationId)
  let conversation: ConversationRecord | null =
    held && isConversation(held as VaultRecord) ? (held as ConversationRecord) : null
  let conversationId = m.conversationId

  if (!conversation) {
    // The conversation was deleted on another device (or never reached the
    // vault). The turns are kept in a new conversation; the deletion stands.
    conversationId = await derivedUuid(`${w.operationId}|${m.conversationId}|recoveredFrom`)
    const first = Math.min(...m.messages.map((x) => x.atMs))
    conversation = {
      t: 'conversation',
      id: conversationId,
      rev: 0,
      createdAtMs: first,
      updatedAtMs: first,
      kind: 'text',
      fields: {},
      journalId: null,
      mirrorId: null,
      interview: null,
      localModelId: null,
      sessions: [],
      batchCount: 0,
      links: [{ rel: 'recoveredFrom', id: m.conversationId }],
    }
    w.notes.push({
      kind: 'recovered',
      itemId: m.conversationId,
      itemType: 'conversation',
      newItemId: conversationId,
      reason: 'deleted-remotely',
    })
  }

  const batches = liveBatches(w, conversationId, conversation.batchCount)
  const present = new Set(batches.flatMap((b) => b.messages.map((x) => x.id)))
  if (m.onlyIfEmpty && present.size > 0) {
    w.notes.push({ kind: 'dropped', itemId: m.conversationId, itemType: 'messages', reason: 'already-present' })
    return
  }
  const fresh = m.messages.filter((x) => !present.has(x.id))
  if (fresh.length === 0) {
    w.notes.push({ kind: 'dropped', itemId: m.conversationId, itemType: 'messages', reason: 'already-present' })
    return
  }

  // Merge into the open (last) batch by message ID, ordered by time then ID;
  // what does not fit starts new batches.
  const last = batches.length > 0 ? batches[batches.length - 1]! : null
  const open = last && last.messages.length < MESSAGES_PER_BATCH ? last : null
  let batchNumber = open ? open.batch : conversation.batchCount
  let queue = [...(open ? open.messages : []), ...fresh].sort(byTimeThenId)
  let batchCount = conversation.batchCount
  while (queue.length > 0) {
    const chunk = queue.slice(0, MESSAGES_PER_BATCH)
    queue = queue.slice(MESSAGES_PER_BATCH)
    put(w, {
      t: 'messages',
      id: messagesBatchId(conversationId, batchNumber),
      conversationId,
      batch: batchNumber,
      messages: clone(chunk),
    })
    batchCount = Math.max(batchCount, batchNumber + 1)
    batchNumber++
  }
  const newest = Math.max(...fresh.map((x) => x.atMs))
  put(w, {
    ...strip(conversation),
    batchCount,
    updatedAtMs: Math.max(conversation.updatedAtMs, newest),
  } as RecordDraft)
}

/**
 * Place an operation's mutations on top of `state`, the resolved head of the
 * vault. Nothing is read or written: the result is the list of records the
 * next revision should hold.
 */
export async function planRebase(
  state: VaultState,
  headRevision: number,
  operationId: string,
  mutations: readonly Mutation[],
): Promise<RebasePlan> {
  const w: Working = { latest: new Map(state.latest), out: new Map(), notes: [], operationId, headRevision }
  for (const mutation of mutations) {
    if (mutation.kind === 'upsert') await planUpsert(w, mutation)
    else if (mutation.kind === 'delete') planDelete(w, mutation)
    else await planAppend(w, mutation)
  }
  return { records: [...w.out.values()], notes: w.notes }
}
