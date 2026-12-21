// Vault records to the decoded models the app renders, and back.
//
// The models are the ones in `lib/firestore/models.ts`, unchanged, so a screen
// cannot tell which store an entry came from. Field names, AAD strings and
// fail-closed rules match `lib/firestore/codec.ts`: an entry whose title or
// content does not decrypt is dropped, optional AI text falls back to empty,
// a message whose text does not decrypt is dropped.
//
// Conventions for records this client writes (the same the format fixtures use):
//   entry fields        title, content, summary.text, insights.text,
//                       cognitiveMap.data, promptText (AAD `journals.<name>`)
//   entry meta          summary, insights, prompts, cognitiveMap (generation
//                       times and models), contentEditedAtMs, editHistory,
//                       emotion, handwritingTranscription, transcriptStatus
//   profile             id `profile`, fields biography and profileDetails.<key>
//   preferences         id `preferences`, fields dailyPrompt.text, list
//                       dailyPrompt.prompts, meta timezone and summaryConfig
//   report              ids report:daily:<date>, report:encouragement:<id>,
//                       report:mirror-inputs:<date>
//   memory              id is the fact ID, meta status / origin / userAuthored

import {
  open,
  seal,
  type ConversationRecord,
  type EntryRecord,
  type GenericRecord,
  type Message,
  type RecordDraft,
  type SealedField,
} from '@argo/vault'
import { isCognitiveMap, type CognitiveMap } from '@/lib/cognitive-map'
import type {
  AIGeneration,
  AIPrompts,
  Chat,
  ChatKind,
  ChatMessage,
  CognitiveMapGeneration,
  EditRecord,
  EmotionScore,
  JournalEntry,
  JournalType,
  MediaItem,
  MessageSource,
  TranscriptStatus,
} from '@/lib/firestore/models'

export const PROFILE_ID = 'profile'
export const PREFERENCES_ID = 'preferences'
export const dailyReportId = (date: string) => `report:daily:${date}`
export const encouragementId = (id: string) => `report:encouragement:${id}`
export const mirrorInputsId = (dateKey: string) => `report:mirror-inputs:${dateKey}`

export const ENTRY_AAD = {
  title: 'journals.title',
  content: 'journals.content',
  summary: 'journals.summary.text',
  insights: 'journals.insights.text',
  cognitiveMap: 'journals.cognitiveMap.data',
  promptText: 'journals.promptText',
  prompt: (index: number) => `journals.prompts.items.${index}`,
} as const

export const ENTRY_FIELD = {
  title: 'title',
  content: 'content',
  summary: 'summary.text',
  insights: 'insights.text',
  cognitiveMap: 'cognitiveMap.data',
  promptText: 'promptText',
} as const

export const CHAT_TITLE_AAD = 'chats.title'
export const MESSAGE_TEXT_AAD = 'messages.text'

// The catalog and older records name entry types in more than one way.
const ENTRY_TYPES: Record<string, JournalType> = {
  text: 'text',
  voice: 'voice',
  video: 'video',
  image: 'image',
  photo: 'image',
  hand: 'hand',
  handwriting: 'hand',
}

const TRANSCRIPT_STATUSES: Record<string, TranscriptStatus> = {
  ready: 'ready',
  done: 'ready',
  processing: 'processing',
  failed: 'failed',
}

const asRecord = (v: unknown): Record<string, unknown> | undefined =>
  v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : undefined
const asString = (v: unknown): string | undefined => (typeof v === 'string' ? v : undefined)
const asNumber = (v: unknown): number | undefined => (typeof v === 'number' && Number.isFinite(v) ? v : undefined)
const asDate = (v: unknown): Date | undefined => (typeof v === 'number' && Number.isFinite(v) ? new Date(v) : undefined)

/** Decrypt an optional field; '' when absent or unreadable. Never surfaces ciphertext. */
export async function openSafe(dek: CryptoKey, field: SealedField | null | undefined): Promise<string> {
  if (!field) return ''
  try {
    return await open(dek, field)
  } catch {
    return ''
  }
}

/** The storage key the existing media routes expect for a root-relative vault reference. */
export function storageKeyForRef(uid: string, ref: string): string {
  return `users/${uid}/${ref}`
}

// ---------------------------------------------------------------- entries

export interface TextEntryInput {
  id: string
  title: string
  content: string
  createdAtMs: number
  updatedAtMs: number
  wordCount: number
  promptText?: string
  incarnation: string
}

export async function buildTextEntryRecord(input: TextEntryInput, dek: CryptoKey): Promise<RecordDraft> {
  const fields: Record<string, SealedField> = {
    [ENTRY_FIELD.title]: await seal(dek, input.title, ENTRY_AAD.title),
    [ENTRY_FIELD.content]: await seal(dek, input.content, ENTRY_AAD.content),
  }
  if (input.promptText !== undefined) {
    fields[ENTRY_FIELD.promptText] = await seal(dek, input.promptText, ENTRY_AAD.promptText)
  }
  return {
    t: 'entry',
    id: input.id,
    createdAtMs: input.createdAtMs,
    updatedAtMs: input.updatedAtMs,
    entryType: 'text',
    wordCount: input.wordCount,
    excludeFromShare: false,
    fields,
    prompts: [],
    meta: {
      summary: null,
      contentEditedAtMs: null,
      editHistory: [],
      emotion: null,
      handwritingTranscription: null,
      transcriptStatus: null,
    },
    attachments: [],
    graph: { incarnation: input.incarnation, generation: 1 },
    links: [],
  }
}

async function decodeGeneration(
  dek: CryptoKey,
  field: SealedField | undefined,
  meta: unknown,
): Promise<AIGeneration | undefined> {
  if (!field) return undefined
  const m = asRecord(meta)
  return {
    text: await openSafe(dek, field),
    generatedAt: asDate(m?.generatedAtMs) ?? new Date(),
    model: asString(m?.model),
  }
}

async function decodeMap(
  dek: CryptoKey,
  field: SealedField | undefined,
  meta: unknown,
): Promise<CognitiveMapGeneration | undefined> {
  if (!field) return undefined
  try {
    const map = JSON.parse(await open(dek, field)) as CognitiveMap
    if (!isCognitiveMap(map)) return undefined
    const m = asRecord(meta)
    return {
      map,
      generatedAt: asDate(m?.generatedAtMs) ?? new Date(),
      model: asString(m?.model) ?? '',
      version: asNumber(m?.version) ?? 0,
    }
  } catch {
    return undefined
  }
}

function decodeEmotion(value: unknown): EmotionScore | undefined {
  const raw = asRecord(value)
  if (!raw) return undefined
  const emotion: EmotionScore = {}
  const source = asString(raw.source)
  if (source !== undefined) emotion.source = source
  const rawScores = asRecord(raw.scores)
  if (rawScores) {
    const scores: Record<string, number> = {}
    for (const [name, s] of Object.entries(rawScores)) {
      const n = asNumber(s)
      if (n !== undefined) scores[name] = n
    }
    if (Object.keys(scores).length > 0) emotion.scores = scores
  }
  if (Array.isArray(raw.top)) {
    const top: { name: string; score: number }[] = []
    for (const item of raw.top) {
      const r = asRecord(item)
      const name = asString(r?.name)
      const score = asNumber(r?.score)
      if (name !== undefined && score !== undefined) top.push({ name, score })
    }
    if (top.length > 0) emotion.top = top
  }
  const model = asString(raw.model)
  if (model !== undefined) emotion.model = model
  const scoredAt = asDate(raw.scoredAtMs)
  if (scoredAt) emotion.scoredAt = scoredAt
  if (!emotion.scores && !emotion.top) return undefined
  return emotion
}

let warnedEntry = false

/**
 * Decode an entry record. `null` when the type is unknown or a required field
 * does not decrypt (fail-closed, logged once).
 */
export async function decodeEntryRecord(uid: string, record: EntryRecord, dek: CryptoKey): Promise<JournalEntry | null> {
  const type = ENTRY_TYPES[record.entryType]
  if (!type) return null
  let title: string
  let content: string
  try {
    if (!record.fields[ENTRY_FIELD.title] || !record.fields[ENTRY_FIELD.content]) throw new Error('missing field')
    title = await open(dek, record.fields[ENTRY_FIELD.title])
    content = await open(dek, record.fields[ENTRY_FIELD.content])
  } catch (err) {
    if (!warnedEntry) {
      warnedEntry = true
      console.warn(`[vault] dropping journal entry ${record.id}: required field failed to decrypt:`, String(err))
    }
    return null
  }
  const meta = record.meta ?? {}
  const media: MediaItem[] = record.attachments.map((a) => {
    const item: MediaItem = { s3Key: storageKeyForRef(uid, a.ref), kind: a.kind }
    if (a.durationSec !== null && a.durationSec !== undefined) item.durationSec = a.durationSec
    if (a.width !== null && a.width !== undefined) item.width = a.width
    if (a.height !== null && a.height !== undefined) item.height = a.height
    if (a.thumbnailRef) item.thumbnailS3Key = storageKeyForRef(uid, a.thumbnailRef)
    return item
  })
  const entry: JournalEntry = {
    id: record.id,
    userId: uid,
    type,
    title,
    content,
    createdAt: new Date(record.createdAtMs),
    updatedAt: new Date(record.updatedAtMs),
    media,
    // Device vector indexes are not part of the vault; a committed entry is not waiting on one.
    vector: { status: 'indexed', chunkCount: 0 },
    wordCount: record.wordCount ?? 0,
    excludeFromShare: record.excludeFromShare === true,
  }
  const handwriting = asRecord(meta.handwritingTranscription)
  if (handwriting && typeof handwriting.modelId === 'string' && typeof handwriting.promptId === 'string') {
    entry.handwritingTranscription = { modelId: handwriting.modelId, promptId: handwriting.promptId }
  }
  const contentEditedAt = asDate(meta.contentEditedAtMs)
  if (contentEditedAt) entry.contentEditedAt = contentEditedAt
  const history: EditRecord[] = (Array.isArray(meta.editHistory) ? meta.editHistory : []).flatMap((item) => {
    const r = asRecord(item)
    const editedAt = asDate(r?.editedAtMs)
    if (!editedAt) return []
    const fields = Array.isArray(r?.fields) ? r.fields.filter((f): f is string => typeof f === 'string') : []
    return [{ editedAt, fields }]
  })
  if (history.length > 0) entry.editHistory = history
  const transcript = TRANSCRIPT_STATUSES[asString(meta.transcriptStatus) ?? '']
  if (transcript) entry.transcriptStatus = transcript

  const summary = await decodeGeneration(dek, record.fields[ENTRY_FIELD.summary], meta.summary)
  if (summary) entry.summary = summary
  const insights = await decodeGeneration(dek, record.fields[ENTRY_FIELD.insights], meta.insights)
  if (insights) entry.insights = insights
  if (record.prompts.length > 0) {
    const m = asRecord(meta.prompts)
    const prompts: AIPrompts = {
      items: await Promise.all(record.prompts.map((p) => openSafe(dek, p))),
      generatedAt: asDate(m?.generatedAtMs) ?? new Date(),
      model: asString(m?.model),
    }
    entry.prompts = prompts
  }
  const cognitiveMap = await decodeMap(dek, record.fields[ENTRY_FIELD.cognitiveMap], meta.cognitiveMap)
  if (cognitiveMap) entry.cognitiveMap = cognitiveMap
  if (record.fields[ENTRY_FIELD.promptText]) {
    entry.promptText = await openSafe(dek, record.fields[ENTRY_FIELD.promptText])
  } else if (typeof meta.promptText === 'string') {
    entry.promptText = meta.promptText
  }
  const emotion = decodeEmotion(meta.emotion)
  if (emotion) entry.emotion = emotion
  return entry
}

// ---------------------------------------------------------------- conversations

export interface ConversationInput {
  personaId?: string
  id: string
  kind: ChatKind
  title: string
  journalId?: string
  nowMs: number
}

export async function buildConversationRecord(input: ConversationInput, dek: CryptoKey): Promise<RecordDraft> {
  return {
    t: 'conversation',
    ...(input.personaId ? { personaId: input.personaId } : {}),
    id: input.id,
    createdAtMs: input.nowMs,
    updatedAtMs: input.nowMs,
    kind: input.kind,
    fields: { title: await seal(dek, input.title, CHAT_TITLE_AAD) },
    journalId: input.journalId ?? null,
    mirrorId: null,
    interview: null,
    localModelId: null,
    sessions: [],
    batchCount: 0,
  }
}

/** Decode a conversation record. Fail-soft on the title, like `decodeChat`. */
export async function decodeConversationRecord(
  uid: string,
  record: ConversationRecord,
  dek: CryptoKey,
  journalTitle?: string,
): Promise<Chat> {
  const chat: Chat = {
    id: record.id,
    userId: uid,
    kind: record.kind === 'voice' ? 'voice' : 'text',
    title: await openSafe(dek, record.fields.title),
    createdAt: new Date(record.createdAtMs),
    lastMessageAt: new Date(record.updatedAtMs),
  }
  if (record.localModelId !== null && record.localModelId !== undefined) chat.localModelID = record.localModelId
  if (record.personaId) chat.personaId = record.personaId
  if (record.mirrorId) chat.mirrorId = record.mirrorId
  if (record.journalId) chat.journalId = record.journalId
  if (journalTitle !== undefined) chat.journalTitle = journalTitle
  return chat
}

export async function buildMessage(
  id: string,
  role: 'user' | 'assistant',
  text: string,
  atMs: number,
  dek: CryptoKey,
): Promise<Message> {
  return {
    id,
    author: role,
    agentId: null,
    atMs,
    inputMode: 'typed',
    sessionId: null,
    voiceSequence: null,
    text: await seal(dek, text, MESSAGE_TEXT_AAD),
    sources: [],
    modelUsage: null,
    promptDetails: null,
    attachments: [],
  }
}

let warnedMessage = false

/** Decode one message. `null` when its text does not decrypt (fail-closed). */
export async function decodeMessageRecord(message: Message, dek: CryptoKey): Promise<ChatMessage | null> {
  let text: string
  try {
    text = await open(dek, message.text)
  } catch (err) {
    if (!warnedMessage) {
      warnedMessage = true
      console.warn(`[vault] dropping message ${message.id}: required field failed to decrypt:`, String(err))
    }
    return null
  }
  const decoded: ChatMessage = {
    id: message.id,
    role: message.author === 'user' ? 'user' : 'assistant',
    text,
    createdAt: new Date(message.atMs),
  }
  const sources: MessageSource[] = []
  for (const source of message.sources) {
    if (!source.journalId || !source.snippet) continue
    let snippet: string
    try {
      snippet = await open(dek, source.snippet)
    } catch {
      continue
    }
    sources.push({
      journalId: source.journalId,
      snippet,
      title: await openSafe(dek, source.title),
      type: source.type ?? '',
      date: source.date ?? '',
      score: source.score ?? 0,
    })
  }
  if (sources.length > 0) decoded.sources = sources
  return decoded
}

// ---------------------------------------------------------------- generic records

/** The sealed fields of a profile, preferences, report or memory record, decrypted fail-soft. */
export async function openGenericSafe(dek: CryptoKey, record: GenericRecord): Promise<Record<string, string>> {
  const out: Record<string, string> = {}
  for (const [name, field] of Object.entries(record.fields)) out[name] = await openSafe(dek, field)
  return out
}
