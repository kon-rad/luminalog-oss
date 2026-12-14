// Views over a resolved vault: ordered timelines, decrypted text and the list
// of media objects a record refers to.

import { open, type SealedField } from './envelope.ts'
import {
  isConversation,
  isEntry,
  isGeneric,
  isMessages,
  messagesBatchId,
  type Attachment,
  type ConversationRecord,
  type EntryRecord,
  type GenericRecord,
  type Message,
  type VaultRecord,
} from './records.ts'
import { liveRecords, type VaultState } from './resolve.ts'

/** Live entries, newest first: createdAtMs descending, then id ascending. */
export function listEntries(state: VaultState): EntryRecord[] {
  return liveRecords(state)
    .filter(isEntry)
    .sort((a, b) => b.createdAtMs - a.createdAtMs || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
}

/** Live conversations, newest first by createdAtMs, then id. */
export function listConversations(state: VaultState): ConversationRecord[] {
  return liveRecords(state)
    .filter(isConversation)
    .sort((a, b) => b.createdAtMs - a.createdAtMs || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
}

/** The messages of one live conversation in stored order: batch number, then position. */
export function conversationMessages(state: VaultState, conversationId: string): Message[] {
  const live = new Map(liveRecords(state).map((r) => [r.id, r]))
  const out: Message[] = []
  const conversation = live.get(conversationId)
  if (!conversation || !isConversation(conversation)) return out
  for (let batch = 0; batch < conversation.batchCount; batch++) {
    const record = live.get(messagesBatchId(conversationId, batch))
    if (record && isMessages(record)) out.push(...record.messages)
  }
  return out
}

export async function openFields(dek: CryptoKey, fields: Record<string, SealedField>): Promise<Record<string, string>> {
  const out: Record<string, string> = {}
  for (const [name, field] of Object.entries(fields)) out[name] = await open(dek, field)
  return out
}

export interface PlainEntry {
  id: string
  entryType: string
  createdAtMs: number
  updatedAtMs: number
  fields: Record<string, string>
  prompts: string[]
}

export async function openEntry(dek: CryptoKey, entry: EntryRecord): Promise<PlainEntry> {
  const prompts: string[] = []
  for (const p of entry.prompts) prompts.push(await open(dek, p))
  return {
    id: entry.id,
    entryType: entry.entryType,
    createdAtMs: entry.createdAtMs,
    updatedAtMs: entry.updatedAtMs,
    fields: await openFields(dek, entry.fields),
    prompts,
  }
}

export interface PlainMessage {
  id: string
  author: string
  agentId: string | null
  atMs: number
  inputMode: string | null
  sessionId: string | null
  text: string
  sources: { journalId: string; snippet: string | null; title: string | null }[]
}

export async function openMessage(dek: CryptoKey, message: Message): Promise<PlainMessage> {
  const sources: PlainMessage['sources'] = []
  for (const s of message.sources) {
    sources.push({
      journalId: s.journalId,
      snippet: s.snippet ? await open(dek, s.snippet) : null,
      title: s.title ? await open(dek, s.title) : null,
    })
  }
  return {
    id: message.id,
    author: message.author,
    agentId: message.agentId,
    atMs: message.atMs,
    inputMode: message.inputMode,
    sessionId: message.sessionId,
    text: await open(dek, message.text),
    sources,
  }
}

export async function openGeneric(
  dek: CryptoKey,
  record: GenericRecord,
): Promise<{ fields: Record<string, string>; lists: Record<string, string[]> }> {
  const lists: Record<string, string[]> = {}
  for (const [name, list] of Object.entries(record.lists ?? {})) {
    const values: string[] = []
    for (const item of list) values.push(await open(dek, item))
    lists[name] = values
  }
  return { fields: await openFields(dek, record.fields), lists }
}

export interface MediaRef {
  ref: string
  sha256: string | null
  bytes: number | null
  /** The record that names the object. */
  ownerId: string
}

function attachmentRefs(ownerId: string, attachments: Attachment[], out: MediaRef[]): void {
  for (const a of attachments) {
    out.push({ ref: a.ref, sha256: a.sha256 ?? null, bytes: a.bytes ?? null, ownerId })
    if (a.thumbnailRef) out.push({ ref: a.thumbnailRef, sha256: a.thumbnailSha256 ?? null, bytes: null, ownerId })
  }
}

/** Every stored media object one record refers to. */
export function mediaRefs(record: VaultRecord): MediaRef[] {
  const out: MediaRef[] = []
  if (isEntry(record)) attachmentRefs(record.id, record.attachments, out)
  else if (isConversation(record)) {
    for (const s of record.sessions) {
      if (s.recording) {
        out.push({
          ref: s.recording.ref,
          sha256: s.recording.sha256 ?? null,
          bytes: s.recording.bytes ?? null,
          ownerId: record.id,
        })
      }
    }
  } else if (isMessages(record)) {
    for (const m of record.messages) attachmentRefs(record.id, m.attachments, out)
  }
  return out
}

/** Every media object the live records refer to, one entry per distinct key. */
export function allMediaRefs(state: VaultState): MediaRef[] {
  const seen = new Map<string, MediaRef>()
  for (const record of liveRecords(state)) {
    for (const m of mediaRefs(record)) {
      const held = seen.get(m.ref)
      if (!held || (held.sha256 === null && m.sha256 !== null)) seen.set(m.ref, m)
    }
  }
  return [...seen.values()].sort((a, b) => (a.ref < b.ref ? -1 : a.ref > b.ref ? 1 : 0))
}

