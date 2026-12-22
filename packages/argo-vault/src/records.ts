// Record types carried by segments and checkpoints, and their validation.

import { isSealedField, type SealedField } from './envelope.ts'
import { FormatError } from './errors.ts'

export const MESSAGES_PER_BATCH = 50

export interface Attachment {
  role: string
  kind: string
  /** Root-relative key of the stored object. */
  ref: string
  cipher: 'LLM1'
  /** Lowercase hex SHA-256 of the stored (encrypted) object, or null when not yet verified. */
  sha256: string | null
  /** Size of the stored (encrypted) object in bytes, or null when unknown. */
  bytes: number | null
  durationSec: number | null
  width: number | null
  height: number | null
  thumbnailRef: string | null
  thumbnailSha256?: string | null
}

export interface ItemLink {
  rel: string
  id: string
}

export interface EntryRecord {
  t: 'entry'
  id: string
  rev: number
  createdAtMs: number
  updatedAtMs: number
  entryType: string
  wordCount: number | null
  excludeFromShare: boolean
  fields: Record<string, SealedField>
  prompts: SealedField[]
  meta: Record<string, unknown>
  attachments: Attachment[]
  graph: { incarnation: string; generation: number } | null
  links: ItemLink[]
  undelete?: true
}

export interface Recording {
  ref: string
  cipher: 'LLM1'
  durationSec: number | null
  sha256?: string | null
  bytes?: number | null
}

export interface ConversationSession {
  sessionId: string
  mode: string
  startedAtMs: number
  recording: Recording | null
}

export interface ConversationRecord {
  personaId?: string
  companionSharing?: boolean
  t: 'conversation'
  id: string
  rev: number
  createdAtMs: number
  updatedAtMs: number
  kind: string
  fields: Record<string, SealedField>
  journalId: string | null
  mirrorId: string | null
  interview: Record<string, unknown> | null
  localModelId: string | null
  sessions: ConversationSession[]
  batchCount: number
  links?: ItemLink[]
  undelete?: true
}

export interface MessageSource {
  journalId: string
  type: string | null
  date: string | null
  score: number | null
  snippet: SealedField | null
  title: SealedField | null
}

export interface Message {
  id: string
  author: string
  agentId: string | null
  atMs: number
  inputMode: string | null
  sessionId: string | null
  voiceSequence: number | null
  text: SealedField
  sources: MessageSource[]
  modelUsage: SealedField | null
  promptDetails: SealedField | null
  attachments: Attachment[]
}

export interface MessagesRecord {
  t: 'messages'
  /** `<conversationId>#<batch, six digits>` */
  id: string
  conversationId: string
  batch: number
  rev: number
  messages: Message[]
  undelete?: true
}

export interface ChunkMapRecord {
  t: 'chunkmap'
  /** `chunkmap:<conversationId>` */
  id: string
  conversationId: string
  rev: number
  chunkerVersion: number
  chunks: { chunkIndex: number; batch: number; firstMessageId: string; lastMessageId: string }[]
  undelete?: true
}

export interface TombstoneRecord {
  t: 'tombstone'
  id: string
  rev: number
  itemType: string
  deletedAtMs: number
  releasedRefs: string[]
}

export const GENERIC_RECORD_TYPES = ['profile', 'preferences', 'report', 'memory', 'state', 'collection'] as const
export type GenericRecordType = (typeof GENERIC_RECORD_TYPES)[number]

/** profile, preferences, report, memory, state and collection share one shape. */
export interface GenericRecord {
  t: GenericRecordType
  id: string
  rev: number
  createdAtMs: number
  updatedAtMs: number
  kind?: string
  fields: Record<string, SealedField>
  /** Ordered sealed values, for fields whose AAD or meaning depends on position. */
  lists?: Record<string, SealedField[]>
  meta: Record<string, unknown>
  links?: ItemLink[]
  undelete?: true
}

/** A record type this codec does not know. Kept and passed through unchanged. */
export interface UnknownRecord {
  t: string
  id: string
  rev: number
  undelete?: true
  [key: string]: unknown
}

export type KnownRecord =
  | EntryRecord
  | ConversationRecord
  | MessagesRecord
  | ChunkMapRecord
  | TombstoneRecord
  | GenericRecord

export type VaultRecord = KnownRecord | UnknownRecord

type DistributiveOmit<T, K extends PropertyKey> = T extends unknown ? Omit<T, K> : never
/** A record before commit assigns its revision. */
export type RecordDraft = DistributiveOmit<KnownRecord, 'rev'>

export function messagesBatchId(conversationId: string, batch: number): string {
  return `${conversationId}#${String(batch).padStart(6, '0')}`
}

export function chunkMapId(conversationId: string): string {
  return `chunkmap:${conversationId}`
}

export function isTombstone(record: VaultRecord): record is TombstoneRecord {
  return record.t === 'tombstone'
}
export function isEntry(record: VaultRecord): record is EntryRecord {
  return record.t === 'entry'
}
export function isConversation(record: VaultRecord): record is ConversationRecord {
  return record.t === 'conversation'
}
export function isMessages(record: VaultRecord): record is MessagesRecord {
  return record.t === 'messages'
}
export function isChunkMap(record: VaultRecord): record is ChunkMapRecord {
  return record.t === 'chunkmap'
}
export function isGeneric(record: VaultRecord): record is GenericRecord {
  return (GENERIC_RECORD_TYPES as readonly string[]).includes(record.t)
}

/**
 * A reference is a root-relative object key. It may not climb out of the root,
 * and it may not name a vault control object (pointer, manifests, segments,
 * checkpoints); only `vault/objects/` is allowed under `vault/`.
 */
export function isValidRef(ref: unknown): ref is string {
  if (typeof ref !== 'string' || ref.length === 0 || ref.length > 1024) return false
  if (ref.startsWith('/') || ref.includes('\\')) return false
  // eslint-disable-next-line no-control-regex
  if (/[\u0000-\u001f\u007f]/.test(ref)) return false
  for (const part of ref.split('/')) {
    if (part === '' || part === '.' || part === '..') return false
  }
  if (ref === 'vault' || (ref.startsWith('vault/') && !ref.startsWith('vault/objects/'))) return false
  return true
}

const HEX64 = /^[0-9a-f]{64}$/

function fail(id: unknown, why: string): never {
  throw new FormatError(`Record ${typeof id === 'string' ? id : '(no id)'}: ${why}`)
}

function isObject(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === 'object' && !Array.isArray(value)
}

function isSafeInt(value: unknown): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value)
}

function checkSealedMap(id: string, name: string, value: unknown): void {
  if (!isObject(value)) fail(id, `${name} must be an object`)
  for (const [k, v] of Object.entries(value)) {
    if (!isSealedField(v)) fail(id, `${name}.${k} is not a sealed field`)
  }
}

function checkSealedOrNull(id: string, name: string, value: unknown): void {
  if (value !== null && value !== undefined && !isSealedField(value)) fail(id, `${name} is not a sealed field`)
}

function checkHash(id: string, name: string, value: unknown): void {
  if (value !== null && value !== undefined && !(typeof value === 'string' && HEX64.test(value))) {
    fail(id, `${name} must be 64 lowercase hex characters or null`)
  }
}

function checkAttachments(id: string, value: unknown): void {
  if (!Array.isArray(value)) fail(id, 'attachments must be an array')
  for (const a of value) {
    if (!isObject(a)) fail(id, 'attachment must be an object')
    if (!isValidRef(a.ref)) fail(id, 'attachment ref is not a valid root-relative key')
    if (a.cipher !== 'LLM1') fail(id, 'attachment cipher must be LLM1')
    checkHash(id, 'attachment sha256', a.sha256)
    if (a.thumbnailRef !== null && a.thumbnailRef !== undefined && !isValidRef(a.thumbnailRef)) {
      fail(id, 'thumbnailRef is not a valid root-relative key')
    }
    checkHash(id, 'attachment thumbnailSha256', a.thumbnailSha256)
  }
}

function checkLinks(id: string, value: unknown): void {
  if (value === undefined) return
  if (!Array.isArray(value)) fail(id, 'links must be an array')
  for (const l of value) {
    if (!isObject(l) || typeof l.rel !== 'string' || typeof l.id !== 'string') fail(id, 'malformed link')
  }
}

/** Validate one decoded record. Unknown record types pass through with only the common checks. */
export function parseRecord(value: unknown): VaultRecord {
  if (!isObject(value)) throw new FormatError('Record is not an object')
  const id = value.id
  if (typeof id !== 'string' || id.length === 0) fail(id, 'id must be a non-empty string')
  if (typeof value.t !== 'string' || value.t.length === 0) fail(id, 't must be a non-empty string')
  if (!isSafeInt(value.rev) || value.rev < 1) fail(id, 'rev must be a positive integer')
  if (value.undelete !== undefined && value.undelete !== true) fail(id, 'undelete may only be true')

  switch (value.t) {
    case 'entry': {
      if (!isSafeInt(value.createdAtMs) || !isSafeInt(value.updatedAtMs)) fail(id, 'missing timestamps')
      if (typeof value.entryType !== 'string') fail(id, 'entryType must be a string')
      checkSealedMap(id, 'fields', value.fields)
      if (!Array.isArray(value.prompts) || !value.prompts.every(isSealedField)) fail(id, 'prompts must be sealed fields')
      if (!isObject(value.meta)) fail(id, 'meta must be an object')
      checkAttachments(id, value.attachments)
      checkLinks(id, value.links)
      if (!Array.isArray(value.links)) fail(id, 'links must be an array')
      break
    }
    case 'conversation': {
      if (!isSafeInt(value.createdAtMs) || !isSafeInt(value.updatedAtMs)) fail(id, 'missing timestamps')
      if (typeof value.kind !== 'string') fail(id, 'kind must be a string')
      checkSealedMap(id, 'fields', value.fields)
      if (!Array.isArray(value.sessions)) fail(id, 'sessions must be an array')
      for (const s of value.sessions) {
        if (!isObject(s) || typeof s.sessionId !== 'string') fail(id, 'malformed session')
        if (s.recording !== null && s.recording !== undefined) {
          const r = s.recording
          if (!isObject(r) || !isValidRef(r.ref) || r.cipher !== 'LLM1') fail(id, 'malformed recording')
          checkHash(id, 'recording sha256', r.sha256)
        }
      }
      if (!isSafeInt(value.batchCount) || value.batchCount < 0) fail(id, 'batchCount must be a non-negative integer')
      checkLinks(id, value.links)
      break
    }
    case 'messages': {
      if (typeof value.conversationId !== 'string' || value.conversationId.length === 0) fail(id, 'missing conversationId')
      if (!isSafeInt(value.batch) || value.batch < 0) fail(id, 'batch must be a non-negative integer')
      if (id !== messagesBatchId(value.conversationId, value.batch)) fail(id, 'id does not match conversationId and batch')
      if (!Array.isArray(value.messages)) fail(id, 'messages must be an array')
      if (value.messages.length > MESSAGES_PER_BATCH) fail(id, `a batch holds at most ${MESSAGES_PER_BATCH} messages`)
      const seen = new Set<string>()
      for (const m of value.messages) {
        if (!isObject(m) || typeof m.id !== 'string' || m.id.length === 0) fail(id, 'malformed message')
        if (seen.has(m.id)) fail(id, `duplicate message ${m.id}`)
        seen.add(m.id)
        if (typeof m.author !== 'string') fail(id, 'message author must be a string')
        if (!isSafeInt(m.atMs)) fail(id, 'message atMs must be an integer')
        if (!isSealedField(m.text)) fail(id, 'message text is not a sealed field')
        if (!Array.isArray(m.sources)) fail(id, 'message sources must be an array')
        for (const s of m.sources) {
          if (!isObject(s)) fail(id, 'malformed message source')
          checkSealedOrNull(id, 'source snippet', s.snippet)
          checkSealedOrNull(id, 'source title', s.title)
        }
        checkSealedOrNull(id, 'modelUsage', m.modelUsage)
        checkSealedOrNull(id, 'promptDetails', m.promptDetails)
        checkAttachments(id, m.attachments)
      }
      break
    }
    case 'chunkmap': {
      if (typeof value.conversationId !== 'string' || value.conversationId.length === 0) fail(id, 'missing conversationId')
      if (id !== chunkMapId(value.conversationId)) fail(id, 'id does not match conversationId')
      if (!isSafeInt(value.chunkerVersion)) fail(id, 'chunkerVersion must be an integer')
      if (!Array.isArray(value.chunks)) fail(id, 'chunks must be an array')
      for (const c of value.chunks) {
        if (!isObject(c) || !isSafeInt(c.chunkIndex) || !isSafeInt(c.batch)) fail(id, 'malformed chunk')
        if (typeof c.firstMessageId !== 'string' || typeof c.lastMessageId !== 'string') fail(id, 'malformed chunk')
      }
      break
    }
    case 'tombstone': {
      if (typeof value.itemType !== 'string' || value.itemType.length === 0) fail(id, 'missing itemType')
      if (value.itemType === 'tombstone') fail(id, 'a tombstone cannot delete a tombstone')
      if (!isSafeInt(value.deletedAtMs)) fail(id, 'deletedAtMs must be an integer')
      if (!Array.isArray(value.releasedRefs) || !value.releasedRefs.every(isValidRef)) {
        fail(id, 'releasedRefs must be valid root-relative keys')
      }
      if (value.undelete !== undefined) fail(id, 'a tombstone cannot carry undelete')
      break
    }
    case 'profile':
    case 'preferences':
    case 'report':
    case 'memory':
    case 'state':
    case 'collection': {
      if (!isSafeInt(value.createdAtMs) || !isSafeInt(value.updatedAtMs)) fail(id, 'missing timestamps')
      checkSealedMap(id, 'fields', value.fields)
      if (value.lists !== undefined) {
        if (!isObject(value.lists)) fail(id, 'lists must be an object')
        for (const [k, list] of Object.entries(value.lists)) {
          if (!Array.isArray(list) || !list.every(isSealedField)) fail(id, `lists.${k} must be sealed fields`)
        }
      }
      if (!isObject(value.meta)) fail(id, 'meta must be an object')
      checkLinks(id, value.links)
      break
    }
    default:
      break
  }
  return value as unknown as VaultRecord
}
