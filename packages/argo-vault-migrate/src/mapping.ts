// Firestore document to vault record. Pure mapping: nothing here reads or
// writes storage.
//
// Rules that hold for every mapper:
// - An existing field envelope is copied as it is, next to the AAD string it was
//   sealed under. Nothing is decrypted and sealed again.
// - A plaintext string where an envelope is expected (rows written before field
//   encryption) is sealed once under the field's AAD and counted.
// - A field the mapper does not know is kept as plaintext metadata when it is
//   plain data. When it looks encrypted the document is refused, because its AAD
//   is unknown and the value could not be opened later.
// - A document that cannot be mapped throws `Unmappable`. A media key the object
//   URL route would refuse throws `RefusedMediaKey`. The caller records both and
//   they block the switch.

import {
  isFieldEnvelope,
  isWrappedKeyEnvelope,
  MAX_SEGMENT_PLAINTEXT_BYTES,
  MESSAGES_PER_BATCH,
  messagesBatchId,
  openField,
  sealField,
  utf8,
  type Attachment,
  type ConversationRecord,
  type EntryRecord,
  type GenericRecord,
  type Message,
  type MessagesRecord,
  type MessageSource,
  type RandomSource,
  type SealedField,
  type VaultRecord,
  type WrappedKeyEnvelope,
} from '../../argo-vault/src/index.ts'
import { mediaRefForKey } from './mediaKeys.ts'
import { isTimestampLike, readTimestamp, type SourceDoc } from './source.ts'

export type EntryDraft = Omit<EntryRecord, 'rev'>
export type ConversationDraft = Omit<ConversationRecord, 'rev'> & { meta: Record<string, unknown> }
export type MessagesDraft = Omit<MessagesRecord, 'rev'>
export type GenericDraft = Omit<GenericRecord, 'rev'>

/** One record must fit a segment with room for the wrapper and its revision number. */
export const RECORD_BYTE_BUDGET = MAX_SEGMENT_PLAINTEXT_BYTES - 4096

export class Unmappable extends Error {
  readonly reason: string
  constructor(reason: string) {
    super(reason)
    this.name = 'Unmappable'
    this.reason = reason
  }
}

export class RefusedMediaKey extends Error {
  readonly key: string
  readonly reason: string
  constructor(key: unknown, reason: string) {
    super(`media key refused: ${reason}`)
    this.name = 'RefusedMediaKey'
    this.key = typeof key === 'string' ? key : ''
    this.reason = reason
  }
}

export interface MapStats {
  /** Plaintext strings sealed during mapping because the row predates field encryption. */
  legacyPlaintextSealed: number
  /** Envelopes opened to prove the key and the AAD. */
  decryptionsChecked: number
  /** `<collection>.<field>` to number of documents: fields kept as plain metadata without a named mapping. */
  unknownFields: Record<string, number>
}

export function newMapStats(): MapStats {
  return { legacyPlaintextSealed: 0, decryptionsChecked: 0, unknownFields: {} }
}

export interface MapContext {
  uid: string
  dek: CryptoKey
  /** Open every envelope of this document after copying it. */
  verifyDecrypt: boolean
  stats: MapStats
  rng?: RandomSource
}

type Data = Record<string, unknown>

function isPlainObject(value: unknown): value is Data {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return false
  const proto = Object.getPrototypeOf(value)
  return proto === Object.prototype || proto === null
}

function asObject(value: unknown): Data | null {
  return value && typeof value === 'object' && !Array.isArray(value) && !isTimestampLike(value) ? (value as Data) : null
}

const str = (v: unknown): string | null => (typeof v === 'string' ? v : null)
const num = (v: unknown): number | null => (typeof v === 'number' && Number.isFinite(v) ? v : null)
const ms = (v: unknown): number | null => readTimestamp(v)?.ms ?? null

/** True when the value is, or holds, something shaped like ciphertext. */
export function looksEncrypted(value: unknown, depth = 0): boolean {
  if (!value || typeof value !== 'object' || depth > 6) return false
  if (Array.isArray(value)) return value.some((v) => looksEncrypted(v, depth + 1))
  const v = value as Data
  if (typeof v.ct === 'string' && typeof v.iv === 'string') return true
  if (isTimestampLike(value)) return false
  return Object.values(v).some((inner) => looksEncrypted(inner, depth + 1))
}

/**
 * Plain JSON for a metadata value. A timestamp becomes epoch milliseconds, and
 * inside an object its key gets an `Ms` suffix. A value JSON cannot carry
 * (bytes, a document reference, a geo point) refuses the document.
 */
export function plainJson(value: unknown, path: string): unknown {
  if (value === null || value === undefined) return null
  if (typeof value === 'string' || typeof value === 'boolean') return value
  if (typeof value === 'number') return Number.isFinite(value) ? value : null
  if (isTimestampLike(value)) return readTimestamp(value)!.ms
  if (Array.isArray(value)) return value.map((v, i) => plainJson(v, `${path}.${i}`))
  if (isPlainObject(value)) {
    const out: Data = {}
    for (const key of Object.keys(value).sort()) {
      const inner = value[key]
      if (inner === undefined) continue
      if (isTimestampLike(inner)) out[`${key}Ms`] = readTimestamp(inner)!.ms
      else out[key] = plainJson(inner, `${path}.${key}`)
    }
    return out
  }
  throw new Unmappable(`unsupported_value:${path}`)
}

/** Fields without a named mapping: kept as plain metadata, or refused when they look encrypted. */
function extras(data: Data, known: ReadonlySet<string>, collection: string, ctx: MapContext): Data | undefined {
  const out: Data = {}
  for (const key of Object.keys(data).sort()) {
    if (known.has(key) || data[key] === undefined) continue
    if (looksEncrypted(data[key])) throw new Unmappable(`unknown_encrypted_field:${key}`)
    const tag = `${collection}.${key}`
    ctx.stats.unknownFields[tag] = (ctx.stats.unknownFields[tag] ?? 0) + 1
    if (isTimestampLike(data[key])) out[`${key}Ms`] = readTimestamp(data[key])!.ms
    else out[key] = plainJson(data[key], key)
  }
  return Object.keys(out).length > 0 ? out : undefined
}

/** Copy an envelope with its AAD, or seal a legacy plaintext string. Null when absent. */
async function sealed(ctx: MapContext, value: unknown, aad: string, name: string, required = false): Promise<SealedField | null> {
  if (value === undefined || value === null) {
    if (required) throw new Unmappable(`missing_field:${name}`)
    return null
  }
  if (typeof value === 'string') {
    ctx.stats.legacyPlaintextSealed++
    return { aad, env: await sealField(ctx.dek, value, aad, ctx.rng) }
  }
  if (!isFieldEnvelope(value)) throw new Unmappable(`bad_envelope:${name}`)
  const field: SealedField = { aad, env: { v: 1, alg: 'A256GCM', iv: value.iv, ct: value.ct, tag: value.tag } }
  if (ctx.verifyDecrypt) {
    try {
      await openField(ctx.dek, field.env, aad)
    } catch {
      throw new Unmappable(`decrypt_failed:${name}`)
    }
    ctx.stats.decryptionsChecked++
  }
  return field
}

function refFor(ctx: MapContext, key: unknown): string {
  const verdict = mediaRefForKey(ctx.uid, key)
  if (!verdict.ok) throw new RefusedMediaKey(key, verdict.reason)
  return verdict.ref
}

export function recordBytes(record: unknown): number {
  return utf8(JSON.stringify(record)).length
}

function checkSize(record: unknown): void {
  if (recordBytes(record) > RECORD_BYTE_BUDGET) throw new Unmappable('record_too_large')
}

// ---------------------------------------------------------------- journals

const ENTRY_TYPES: Record<string, string> = {
  text: 'text',
  voice: 'voice',
  video: 'video',
  image: 'photo',
  hand: 'handwriting',
}

const JOURNAL_FIELDS = new Set([
  'userId', 'type', 'title', 'content', 'createdAt', 'updatedAt', 'wordCount', 'media', 'vector',
  'contentEditedAt', 'editHistory', 'transcriptStatus', 'processingStatus', 'processingError',
  'excludeFromShare', 'emotion', 'handwritingTranscription', 'graphSourceIncarnation',
  'graphSourceGeneration', 'summary', 'insights', 'prompts', 'cognitiveMap', 'promptText',
])

function generationMeta(source: Data, extraKeys: string[] = []): Data {
  const out: Data = { generatedAtMs: ms(source.generatedAt), model: str(source.model) }
  for (const key of extraKeys) out[key] = plainJson(source[key], key)
  return out
}

export async function mapJournal(doc: SourceDoc, ctx: MapContext): Promise<EntryDraft> {
  const d = doc.data
  if (d.userId !== ctx.uid) throw new Unmappable('wrong_owner')
  const created = ms(d.createdAt)
  if (created === null) throw new Unmappable('missing_field:createdAt')
  const type = str(d.type)
  if (!type) throw new Unmappable('missing_field:type')

  const fields: Record<string, SealedField> = {}
  const put = async (name: string, value: unknown, aad: string, required = false): Promise<void> => {
    const field = await sealed(ctx, value, aad, name, required)
    if (field) fields[name] = field
  }
  await put('title', d.title, 'journals.title', true)
  await put('content', d.content, 'journals.content', true)
  await put('promptText', d.promptText, 'journals.promptText')

  const meta: Data = { sourceType: type }
  const summary = asObject(d.summary)
  if (summary) {
    await put('summary.text', summary.text, 'journals.summary.text')
    meta.summary = generationMeta(summary)
  }
  const insights = asObject(d.insights)
  if (insights) {
    await put('insights.text', insights.text, 'journals.insights.text')
    meta.insights = generationMeta(insights)
  }
  const cognitiveMap = asObject(d.cognitiveMap)
  if (cognitiveMap) {
    await put('cognitiveMap.data', cognitiveMap.data, 'journals.cognitiveMap.data')
    meta.cognitiveMap = generationMeta(cognitiveMap, ['version'])
  }
  const prompts: SealedField[] = []
  const promptSet = asObject(d.prompts)
  if (promptSet) {
    const items = Array.isArray(promptSet.items) ? promptSet.items : []
    for (let i = 0; i < items.length; i++) {
      // The index is part of the AAD, so every position must be kept.
      prompts.push((await sealed(ctx, items[i], `journals.prompts.items.${i}`, `prompts.items.${i}`, true))!)
    }
    meta.prompts = generationMeta(promptSet)
  }

  meta.contentEditedAtMs = ms(d.contentEditedAt)
  meta.editHistory = (Array.isArray(d.editHistory) ? d.editHistory : []).map((item, i) => {
    const r = asObject(item)
    if (!r) throw new Unmappable(`bad_edit_record:${i}`)
    return { editedAtMs: ms(r.editedAt), fields: plainJson(r.fields ?? [], 'editHistory.fields') }
  })
  meta.emotion = d.emotion === undefined ? null : plainJson(d.emotion, 'emotion')
  meta.handwritingTranscription =
    d.handwritingTranscription === undefined ? null : plainJson(d.handwritingTranscription, 'handwritingTranscription')
  meta.transcriptStatus = str(d.transcriptStatus)
  const extra = extras(d, JOURNAL_FIELDS, 'journals', ctx)
  if (extra) meta.extra = extra

  const attachments: Attachment[] = []
  for (const item of Array.isArray(d.media) ? d.media : []) {
    const m = asObject(item)
    if (!m || typeof m.kind !== 'string') throw new Unmappable('bad_media_item')
    attachments.push({
      role: 'original',
      kind: m.kind,
      ref: refFor(ctx, m.s3Key),
      cipher: 'LLM1',
      sha256: null,
      bytes: null,
      durationSec: num(m.durationSec),
      width: num(m.width),
      height: num(m.height),
      thumbnailRef: m.thumbnailS3Key === undefined || m.thumbnailS3Key === null ? null : refFor(ctx, m.thumbnailS3Key),
      thumbnailSha256: null,
    })
  }

  const incarnation = str(d.graphSourceIncarnation)
  const generation = num(d.graphSourceGeneration)
  const record: EntryDraft = {
    t: 'entry',
    id: doc.id,
    createdAtMs: created,
    updatedAtMs: ms(d.updatedAt) ?? created,
    entryType: ENTRY_TYPES[type] ?? type,
    wordCount: num(d.wordCount),
    excludeFromShare: d.excludeFromShare === true,
    fields,
    prompts,
    meta,
    attachments,
    graph: incarnation !== null && generation !== null ? { incarnation, generation } : null,
    links: [],
  }
  checkSize(record)
  return record
}

// ---------------------------------------------------------------- chats

const CHAT_FIELDS = new Set([
  'userId', 'kind', 'title', 'rawTranscript', 'createdAt', 'lastMessageAt', 'vapiCallId', 'journalId',
  'journalTitle', 'personaId', 'companionSharing', 'mirrorId', 'interviewId', 'interviewSection', 'interviewItem', 'interviewSectionDone',
  'recordingPath', 'recordingDurationSeconds', 'pendingRecordingKey', 'uploadingRecordingKeys',
  'localModelID', 'graphSourceIncarnation', 'graphSourceGeneration',
])

export interface MappedChat {
  /** `batchCount` is 0 here; the caller sets it once the messages are batched. */
  record: ConversationDraft
  /** The session voice messages belong to, or null. */
  sessionId: string | null
  /** True when a call recording is still being uploaded or finalized. */
  pendingRecording: boolean
}

export async function mapChat(doc: SourceDoc, ctx: MapContext): Promise<MappedChat> {
  const d = doc.data
  if (d.userId !== ctx.uid) throw new Unmappable('wrong_owner')
  const created = ms(d.createdAt)
  if (created === null) throw new Unmappable('missing_field:createdAt')
  const fields: Record<string, SealedField> = {}
  const title = await sealed(ctx, d.title, 'chats.title', 'title')
  if (title) fields.title = title
  const transcript = await sealed(ctx, d.rawTranscript, 'chats.rawTranscript', 'rawTranscript')
  if (transcript) fields.rawTranscript = transcript

  const callId = str(d.vapiCallId)
  const recordingPath = str(d.recordingPath)
  // Recordings of the first hosted calls sit at `voice/<uid>/<call>.wav`, outside
  // the account folder. The vault cannot reference them: the conversation is
  // kept, and the old key is recorded so the object can still be found.
  const legacyRecording = recordingPath !== null && recordingPath.startsWith(`voice/${ctx.uid}/`)
  const recordingRef = recordingPath && !legacyRecording ? refFor(ctx, recordingPath) : null
  const sessionId = callId ?? (recordingRef ? recordingRef.replace(/^voice\//, '').replace(/\.[A-Za-z0-9]+$/, '') : null)
  const sessions: ConversationRecord['sessions'] = []
  if (sessionId !== null) {
    sessions.push({
      sessionId,
      mode: 'voice',
      startedAtMs: created,
      recording: recordingRef
        ? { ref: recordingRef, cipher: 'LLM1', durationSec: num(d.recordingDurationSeconds), sha256: null, bytes: null }
        : null,
    })
  }

  const interview =
    d.interviewId !== undefined || d.interviewSection !== undefined || d.interviewItem !== undefined ||
    d.interviewSectionDone !== undefined
      ? {
          id: str(d.interviewId),
          section: str(d.interviewSection),
          item: str(d.interviewItem),
          sectionDone: typeof d.interviewSectionDone === 'boolean' ? d.interviewSectionDone : null,
        }
      : null

  const meta: Data = {}
  const incarnation = str(d.graphSourceIncarnation)
  const generation = num(d.graphSourceGeneration)
  if (incarnation !== null && generation !== null) meta.graph = { incarnation, generation }
  if (legacyRecording) meta.legacyRecordingKey = recordingPath
  const extra = extras(d, CHAT_FIELDS, 'chats', ctx)
  if (extra) meta.extra = extra

  const uploading = Array.isArray(d.uploadingRecordingKeys) ? d.uploadingRecordingKeys.length : 0
  const record: ConversationDraft = {
    t: 'conversation',
    id: doc.id,
    createdAtMs: created,
    updatedAtMs: ms(d.lastMessageAt) ?? created,
    kind: str(d.kind) ?? 'text',
    fields,
    journalId: str(d.journalId),
    mirrorId: str(d.mirrorId),
    ...(typeof d.personaId === 'string' ? { personaId: d.personaId } : {}),
    ...(typeof d.companionSharing === 'boolean' ? { companionSharing: d.companionSharing } : {}),
    interview,
    // An empty string is a real value here: it marks a conversation that used a local model.
    localModelId: Object.prototype.hasOwnProperty.call(d, 'localModelID') ? (str(d.localModelID) ?? '') : null,
    sessions,
    batchCount: 0,
    links: [],
    meta,
  }
  checkSize(record)
  return { record, sessionId, pendingRecording: typeof d.pendingRecordingKey === 'string' || uploading > 0 }
}

// ---------------------------------------------------------------- messages

const MESSAGE_FIELDS = new Set([
  'role', 'text', 'createdAt', 'voiceSequence', 'sources', 'modelUsage', 'promptDetails',
  'promptDetailsExceededStorageLimit',
])

/** A mapped message with what is needed to order it exactly as the source does. */
export interface OrderedMessage {
  message: Message
  subMsNanos: number
}

export async function mapMessage(
  doc: SourceDoc,
  chat: { kind: string; sessionId: string | null },
  ctx: MapContext,
): Promise<OrderedMessage> {
  const d = doc.data
  const role = str(d.role)
  if (!role) throw new Unmappable('missing_field:role')
  const at = readTimestamp(d.createdAt)
  if (!at) throw new Unmappable('missing_field:createdAt')
  const text = (await sealed(ctx, d.text, 'messages.text', 'text', true))!
  const sources: MessageSource[] = []
  const rawSources = Array.isArray(d.sources) ? d.sources : []
  for (let i = 0; i < rawSources.length; i++) {
    const s = asObject(rawSources[i])
    if (!s) throw new Unmappable(`bad_source:${i}`)
    sources.push({
      journalId: str(s.journalId) ?? '',
      type: str(s.type),
      date: str(s.date),
      score: num(s.score),
      snippet: await sealed(ctx, s.snippet, `messages.sources.${i}.snippet`, `sources.${i}.snippet`),
      title: await sealed(ctx, s.title, `messages.sources.${i}.title`, `sources.${i}.title`),
    })
  }
  const voiceSequence = num(d.voiceSequence)
  const voice = voiceSequence !== null || chat.kind === 'voice'
  const message: Message & Data = {
    id: doc.id,
    author: role,
    agentId: null,
    atMs: at.ms,
    inputMode: voice ? 'voice' : 'typed',
    sessionId: voice ? chat.sessionId : null,
    voiceSequence,
    text,
    sources,
    modelUsage: await sealed(ctx, d.modelUsage, 'messages.modelUsage', 'modelUsage'),
    promptDetails: await sealed(ctx, d.promptDetails, 'messages.promptDetails', 'promptDetails'),
    attachments: [],
  }
  if (d.promptDetailsExceededStorageLimit === true) message.promptDetailsExceededStorageLimit = true
  const extra = extras(d, MESSAGE_FIELDS, 'messages', ctx)
  if (extra) message.extra = extra
  // A batch is one record, so one message has to fit a record on its own.
  checkSize({ t: 'messages', id: 'x'.repeat(64), conversationId: 'x'.repeat(48), batch: 0, messages: [message] })
  return { message, subMsNanos: at.subMsNanos }
}

/** Source order: time, then call sequence, then ID. Stable for any input order. */
export function orderMessages(messages: OrderedMessage[]): Message[] {
  return [...messages]
    .sort((a, b) => {
      if (a.message.atMs !== b.message.atMs) return a.message.atMs - b.message.atMs
      if (a.subMsNanos !== b.subMsNanos) return a.subMsNanos - b.subMsNanos
      const sa = a.message.voiceSequence ?? 0
      const sb = b.message.voiceSequence ?? 0
      if (sa !== sb) return sa - sb
      return a.message.id < b.message.id ? -1 : a.message.id > b.message.id ? 1 : 0
    })
    .map((m) => m.message)
}

/**
 * Cut an ordered message list into batch records. A batch holds at most 50
 * messages and closes early when one more message would push the record past
 * the segment budget. The cut depends only on the ordered list, so running it
 * again over the same messages gives the same batch IDs with the same content:
 * a restart rewrites batches, it never appends a copy.
 */
export function batchMessages(conversationId: string, ordered: Message[]): MessagesDraft[] {
  const batches: MessagesDraft[] = []
  let current: Message[] = []
  let size = 0
  const close = (): void => {
    if (current.length === 0) return
    const batch = batches.length
    batches.push({ t: 'messages', id: messagesBatchId(conversationId, batch), conversationId, batch, messages: current })
    current = []
    size = 0
  }
  const overhead = 256 + conversationId.length * 2
  for (const message of ordered) {
    const bytes = recordBytes(message) + 1
    if (current.length >= MESSAGES_PER_BATCH || (current.length > 0 && overhead + size + bytes > RECORD_BYTE_BUDGET)) close()
    current.push(message)
    size += bytes
  }
  close()
  return batches
}

// ---------------------------------------------------------------- users/{uid}

/** Fields of users/{uid} that stay on Firebase this release (billing, consent, keys, identity, counters). */
export const USER_FIELDS_THAT_STAY = new Set([
  'entitlement', 'voiceCredits', 'consent', 'soulPublicNft', 'wrappedKeys', 'zkKeyVersion', 'zkMigratedAt',
  'walletAddress', 'walletAddressSolana', 'wallet', 'nft', 'constellation', 'username', 'usernameChangedAt',
  'displayName', 'email', 'photoURL', 'createdAt', 'stats', 'storage', 'totalMinutesInApp', 'journalStore',
])
const USER_FIELDS_MAPPED = new Set(['biography', 'profileDetails', 'timezone', 'summaryConfig', 'dailyPrompt'])

export interface MappedUser {
  profile: GenericDraft
  preferences: GenericDraft
  /** Wrapped key slots, copied into the vault header. */
  keySlots: Record<string, WrappedKeyEnvelope>
  /** Fields that are neither mapped nor on the list of fields that stay. Reported, not copied. */
  unclassifiedFields: string[]
}

export async function mapUser(doc: SourceDoc | null, ctx: MapContext): Promise<MappedUser> {
  const d: Data = doc?.data ?? {}
  const created = ms(d.createdAt) ?? 0
  const unclassified: string[] = []
  for (const key of Object.keys(d).sort()) {
    if (USER_FIELDS_THAT_STAY.has(key) || USER_FIELDS_MAPPED.has(key)) continue
    if (looksEncrypted(d[key])) throw new Unmappable(`unknown_encrypted_field:${key}`)
    unclassified.push(key)
  }

  const profileFields: Record<string, SealedField> = {}
  const biography = await sealed(ctx, d.biography, 'users.biography', 'biography')
  if (biography) profileFields.biography = biography
  const details = asObject(d.profileDetails)
  for (const key of Object.keys(details ?? {}).sort()) {
    const field = await sealed(ctx, details![key], `users.profileDetails.${key}`, `profileDetails.${key}`)
    if (field) profileFields[`profileDetails.${key}`] = field
  }
  const profile: GenericDraft = {
    t: 'profile', id: 'profile', createdAtMs: created, updatedAtMs: created, fields: profileFields, lists: {}, meta: {},
  }

  const prefFields: Record<string, SealedField> = {}
  const prefLists: Record<string, SealedField[]> = {}
  const prefMeta: Data = { timezone: str(d.timezone) }
  const summaryConfig = asObject(d.summaryConfig)
  if (summaryConfig) prefMeta.summaryConfig = plainJson(summaryConfig, 'summaryConfig')
  const dailyPrompt = asObject(d.dailyPrompt)
  if (dailyPrompt) {
    const text = await sealed(ctx, dailyPrompt.text, 'users.dailyPrompt.text', 'dailyPrompt.text')
    if (text) prefFields['dailyPrompt.text'] = text
    const items = Array.isArray(dailyPrompt.prompts) ? dailyPrompt.prompts : []
    const list: SealedField[] = []
    const plainItems: Data[] = []
    for (let i = 0; i < items.length; i++) {
      const item = asObject(items[i])
      if (!item) throw new Unmappable(`bad_daily_prompt:${i}`)
      list.push((await sealed(ctx, item.text, 'users.dailyPrompt.prompts.text', `dailyPrompt.prompts.${i}.text`, true))!)
      const { text: _text, ...rest } = item
      plainItems.push(plainJson(rest, `dailyPrompt.prompts.${i}`) as Data)
    }
    if (list.length > 0) prefLists['dailyPrompt.prompts'] = list
    const { text: _text, prompts: _prompts, ...rest } = dailyPrompt
    prefMeta.dailyPrompt = { ...(plainJson(rest, 'dailyPrompt') as Data), prompts: plainItems }
  }
  const preferences: GenericDraft = {
    t: 'preferences', id: 'preferences', createdAtMs: created, updatedAtMs: created,
    fields: prefFields, lists: prefLists, meta: prefMeta,
  }

  const keySlots: Record<string, WrappedKeyEnvelope> = {}
  const wrapped = asObject(d.wrappedKeys)
  for (const method of Object.keys(wrapped ?? {}).sort()) {
    const slot = wrapped![method]
    if (isWrappedKeyEnvelope(slot)) keySlots[method] = { v: 1, iv: slot.iv, ct: slot.ct, tag: slot.tag }
  }
  checkSize(profile)
  checkSize(preferences)
  return { profile, preferences, keySlots, unclassifiedFields: unclassified }
}

// ---------------------------------------------------------------- reports, facts, state

export interface GenericSpec {
  t: GenericRecord['t']
  kind?: string
  /** Label used for unknown-field statistics. */
  collection: string
  idFor: (docId: string) => string
  /** Field name to AAD string. */
  encrypted: Record<string, string>
  required?: string[]
  /** At least one of these fields must be present. */
  requireOneOf?: string[]
  /** Timestamp fields tried in order for createdAtMs and updatedAtMs. */
  created: string[]
  updated: string[]
  /** Last resort for createdAtMs when the document has no timestamp. */
  createdFromId?: (docId: string, data: Data) => number | null
}

export async function mapGeneric(spec: GenericSpec, doc: SourceDoc, ctx: MapContext): Promise<GenericDraft> {
  const d = doc.data
  const fields: Record<string, SealedField> = {}
  for (const [name, aad] of Object.entries(spec.encrypted)) {
    const field = await sealed(ctx, d[name], aad, name, spec.required?.includes(name) ?? false)
    if (field) fields[name] = field
  }
  if (spec.requireOneOf && !spec.requireOneOf.some((name) => name in fields)) {
    throw new Unmappable(`missing_field:${spec.requireOneOf.join('|')}`)
  }
  const meta: Data = {}
  for (const key of Object.keys(d).sort()) {
    if (key in spec.encrypted || d[key] === undefined) continue
    if (looksEncrypted(d[key])) throw new Unmappable(`unknown_encrypted_field:${key}`)
    if (isTimestampLike(d[key])) meta[`${key}Ms`] = readTimestamp(d[key])!.ms
    else meta[key] = plainJson(d[key], key)
  }
  const pick = (names: string[]): number | null => {
    for (const name of names) {
      const value = ms(d[name])
      if (value !== null && isTimestampLike(d[name])) return value
    }
    return null
  }
  const created = pick(spec.created) ?? spec.createdFromId?.(doc.id, d) ?? 0
  const record: GenericDraft = {
    t: spec.t,
    id: spec.idFor(doc.id),
    createdAtMs: created,
    updatedAtMs: pick(spec.updated) ?? created,
    fields,
    lists: {},
    meta,
  }
  if (spec.kind !== undefined) record.kind = spec.kind
  checkSize(record)
  return record
}

/** Daily report IDs are `<date>_<millis>`; older ones are the date alone. */
function dailyReportTime(docId: string, data: Data): number | null {
  const suffix = /_(\d{10,16})$/.exec(docId)
  if (suffix) return Number(suffix[1])
  const date = str(data.date) ?? docId
  const parsed = Date.parse(`${date.slice(0, 10)}T00:00:00Z`)
  return Number.isNaN(parsed) ? null : parsed
}

export const DAILY_REPORT: GenericSpec = {
  t: 'report',
  kind: 'daily',
  collection: 'dailyReports.days',
  idFor: (id) => `report:daily:${id}`,
  encrypted: {
    insights: 'dailyReports.insights',
    findings: 'dailyReports.findings',
    question: 'dailyReports.question',
    emotionSummary: 'dailyReports.emotionSummary',
  },
  created: ['generatedAt', 'createdAt'],
  updated: ['updatedAt', 'generatedAt'],
  createdFromId: dailyReportTime,
}

export const ENCOURAGEMENT: GenericSpec = {
  t: 'report',
  kind: 'encouragement',
  collection: 'dailyEncouragements.messages',
  idFor: (id) => `report:encouragement:${id}`,
  // The first version of this store wrote `title` and `body` in place of `text`.
  encrypted: {
    text: 'dailyEncouragements.text',
    title: 'dailyEncouragements.title',
    body: 'dailyEncouragements.body',
  },
  requireOneOf: ['text', 'body'],
  created: ['createdAt'],
  updated: ['deliveredAt', 'createdAt'],
}

export const MIRROR_INPUTS: GenericSpec = {
  t: 'report',
  kind: 'mirror-inputs',
  collection: 'dailyEncouragements.inputs',
  idFor: (id) => `report:mirror-inputs:${id}`,
  encrypted: {
    sources: 'dailyEncouragementInputs.sources',
    system: 'dailyEncouragementInputs.system',
    user: 'dailyEncouragementInputs.user',
  },
  created: ['createdAt'],
  updated: ['createdAt'],
}

export const USER_FACT: GenericSpec = {
  t: 'memory',
  collection: 'userFacts.facts',
  idFor: (id) => id,
  encrypted: {
    category: 'userFacts.category',
    subject: 'userFacts.subject',
    statement: 'userFacts.statement',
    proposal: 'userFacts.proposal',
    meta: 'userFacts.meta',
  },
  created: ['createdAt', 'firstObservedAt'],
  updated: ['updatedAt', 'lastConfirmedAt', 'createdAt'],
}

export const FACT_STATE: GenericSpec = {
  t: 'state',
  collection: 'userFacts.state',
  idFor: (id) => `state:${id}`,
  encrypted: {},
  created: ['createdAt'],
  updated: ['updatedAt'],
}

// ---------------------------------------------------------------- catalog delta

export interface CatalogDeltaItem {
  itemId: string
  itemType: string
  parentId?: string | null
  entryType?: string | null
  createdAtMs: number
  updatedAtMs: number
  deleted: boolean
  segmentKey: string
  refs: string[]
  flags: Record<string, unknown>
}

function clampMs(value: unknown): number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 ? value : 0
}

/** The catalog row for one stored record: types, dates and object keys only, never content. */
export function catalogDeltaFor(record: VaultRecord, segmentKey: string): CatalogDeltaItem {
  const r = record as Data & VaultRecord
  const base = { itemId: record.id, segmentKey, refs: [] as string[], flags: {} as Record<string, unknown> }
  switch (record.t) {
    case 'entry': {
      const entry = record as EntryRecord
      const refs: string[] = []
      for (const a of entry.attachments) {
        refs.push(a.ref)
        if (a.thumbnailRef) refs.push(a.thumbnailRef)
      }
      const thumbnail = entry.attachments.find((a) => a.thumbnailRef)?.thumbnailRef
      return {
        ...base,
        itemType: 'entry',
        entryType: entry.entryType,
        createdAtMs: clampMs(entry.createdAtMs),
        updatedAtMs: clampMs(entry.updatedAtMs),
        deleted: false,
        refs: [...new Set(refs)],
        flags: thumbnail ? { thumbnailRef: thumbnail } : {},
      }
    }
    case 'conversation': {
      const conversation = record as ConversationRecord
      const refs = conversation.sessions.flatMap((s) => (s.recording ? [s.recording.ref] : []))
      return {
        ...base,
        itemType: 'conversation',
        createdAtMs: clampMs(conversation.createdAtMs),
        updatedAtMs: clampMs(conversation.updatedAtMs),
        deleted: false,
        refs: [...new Set(refs)],
        flags: conversation.localModelId !== null ? { localModel: true } : {},
      }
    }
    case 'messages': {
      const batch = record as MessagesRecord
      const first = batch.messages[0]?.atMs ?? 0
      const last = batch.messages[batch.messages.length - 1]?.atMs ?? first
      return {
        ...base,
        itemType: 'messages',
        parentId: batch.conversationId,
        createdAtMs: clampMs(first),
        updatedAtMs: clampMs(last),
        deleted: false,
      }
    }
    case 'tombstone': {
      const at = clampMs(r.deletedAtMs)
      return { ...base, itemType: String(r.itemType), createdAtMs: at, updatedAtMs: at, deleted: true }
    }
    default:
      return {
        ...base,
        itemType: record.t,
        createdAtMs: clampMs(r.createdAtMs),
        updatedAtMs: clampMs(r.updatedAtMs),
        deleted: false,
      }
  }
}
