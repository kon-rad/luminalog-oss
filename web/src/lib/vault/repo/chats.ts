// Conversations and their messages on a vault account: the counterpart of
// `lib/firestore/chats.ts` and of the message functions in
// `lib/firestore/chatOpening.ts`. A conversation is one record; its messages
// live in ordered batches of up to 50.

import {
  isConversation,
  isEntry,
  seal,
  type ConversationRecord,
  type EntryRecord,
  type VaultRecord,
} from '@argo/vault'
import type { Chat, ChatKind, ChatMessage } from '@/lib/firestore/models'
import { applyPatch, type RecordPatch } from '../sync/mutations'
import { liveQuery, liveTimeline, loadMore } from './live'
import type { ViewRecord } from './reader'
import {
  CHAT_TITLE_AAD,
  ENTRY_FIELD,
  buildConversationRecord,
  buildMessage,
  decodeConversationRecord,
  decodeMessageRecord,
  openSafe,
} from './recordCodec'
import type { VaultSession } from './session'

export interface CreateChatInput {
  personaId?: string
  kind?: ChatKind
  title?: string
  journalId?: string
  /** Not stored in the vault: the title is read from the entry when the chat is shown. */
  journalTitle?: string
}

// Only the tab that created this chat may start its opening turn.
let freshTextChat: { id: string; uid: string } | undefined
export function markFresh(id: string, uid: string) { freshTextChat = { id, uid } }
export function takeFreshTextChat(id: string, uid: string): boolean {
  if (freshTextChat?.id !== id || freshTextChat.uid !== uid) return false
  freshTextChat = undefined
  return true
}

function asConversation(record: ViewRecord | null | undefined): ConversationRecord | null {
  return record && isConversation(record as VaultRecord) ? (record as ConversationRecord) : null
}

async function decodeChats(session: VaultSession, records: ViewRecord[]): Promise<Chat[]> {
  const conversations = records.map(asConversation).filter((c): c is ConversationRecord => c !== null)
  // The linked entry's title is not copied into the conversation. Resolve the visible ones in one call.
  const journalIds = [...new Set(conversations.map((c) => c.journalId).filter((id): id is string => !!id))]
  const entries = journalIds.length > 0 ? await session.reader.getMany(journalIds).catch(() => new Map()) : new Map()
  const dek = session.dek()
  const chats = await Promise.all(
    conversations.map(async (record) => {
      const linked = record.journalId ? entries.get(record.journalId) : undefined
      const journalTitle =
        linked && isEntry(linked as VaultRecord)
          ? await openSafe(dek, (linked as EntryRecord).fields[ENTRY_FIELD.title])
          : undefined
      return decodeConversationRecord(session.uid, record, dek, journalTitle)
    }),
  )
  // Most recently active first, among the pages loaded so far.
  return chats.sort((a, b) => b.lastMessageAt.getTime() - a.lastMessageAt.getTime())
}

/** Create a conversation. `kind` defaults to `'text'`, `title` to `'New chat'`. Returns its ID. */
export async function createChat(session: VaultSession, input: CreateChatInput = {}): Promise<string> {
  const kind: ChatKind = input.kind ?? 'text'
  const id = (input.personaId ? 'companion-' : '') + crypto.randomUUID()
  const record = await buildConversationRecord(
    { id, kind, personaId: input.personaId, title: input.title ?? 'New chat', journalId: input.journalId, nowMs: session.now() },
    session.dek(),
  )
  await session.engine.enqueue([
    {
      kind: 'upsert',
      id,
      itemType: 'conversation',
      baseRev: null,
      result: record,
      patch: null,
      onDivergence: 'overwrite',
      contentFields: [],
      baseFields: {},
    },
  ])
  if (input.personaId) await session.engine.drain()
  if (kind === 'text' || input.personaId) freshTextChat = { id, uid: session.uid }
  return id
}

/** One conversation, decoded; `null` when it does not exist or was deleted. */
export async function getChat(session: VaultSession, chatId: string): Promise<Chat | null> {
  const record = asConversation(await session.reader.get(chatId))
  return record ? (await decodeChats(session, [record]))[0] ?? null : null
}

/**
 * Live conversations, one page of 20 at a time. The catalog pages by creation
 * date; within the pages shown, the most recently active comes first.
 */
export function streamChats(
  session: VaultSession,
  uid: string,
  onData: (chats: Chat[]) => void,
  onError?: (e: unknown) => void,
): () => void {
  if (uid !== session.uid) {
    onError?.(new Error('chats: the stream was opened for another account'))
    return () => {}
  }
  return liveTimeline(session, 'conversation', (records) => decodeChats(session, records), onData, onError)
}

/** Show one more page in every open conversation stream. False when there is nothing more. */
export function loadMoreChats(session: VaultSession): boolean {
  return loadMore(session, 'conversation')
}

/** Every message of a conversation, oldest first. `strict` fails when one cannot be decrypted. */
export async function listMessages(session: VaultSession, chatId: string, strict = false): Promise<ChatMessage[]> {
  const found = await session.reader.messages(chatId)
  if (!found) {
    if (strict) throw new Error('Conversation unavailable')
    return []
  }
  const dek = session.dek()
  const decoded = await Promise.all(
    found.messages.map((message) => session.decode(message, () => decodeMessageRecord(message, dek))),
  )
  if (strict && decoded.some((m) => m === null)) throw new Error('The full conversation could not be restored')
  return decoded.filter((m): m is ChatMessage => m !== null)
}

/** Live messages of a conversation, oldest first. Undecryptable messages are dropped. */
export function streamMessages(
  session: VaultSession,
  chatId: string,
  onData: (messages: ChatMessage[]) => void,
  onError?: (e: unknown) => void,
): () => void {
  return liveQuery(
    session,
    () => listMessages(session, chatId),
    onData,
    onError,
    (ids) => ids.some((id) => id === chatId || id.startsWith(`${chatId}#`)),
  )
}

/** Rename a conversation. The last rename wins; no sibling is made for a title. */
export async function updateChatTitle(session: VaultSession, chatId: string, title: string): Promise<void> {
  const record = asConversation(await session.reader.get(chatId))
  if (!record) throw new Error(`chats: conversation ${chatId} not found`)
  const patch: RecordPatch = { fields: { title: await seal(session.dek(), title, CHAT_TITLE_AAD) } }
  await session.engine.enqueue([
    {
      kind: 'upsert',
      id: chatId,
      itemType: 'conversation',
      baseRev: typeof record.rev === 'number' ? record.rev : null,
      result: applyPatch(record, patch),
      patch,
      onDivergence: 'overwrite',
      contentFields: [],
      baseFields: {},
    },
  ])
}

/** Delete a conversation with its message batches and chunk map. */
export async function deleteChat(session: VaultSession, chatId: string): Promise<void> {
  await session.engine.enqueue([{ kind: 'delete', id: chatId, itemType: 'conversation', deletedAtMs: session.now() }])
}

/**
 * Store one turn. Idempotent by message ID: a retry after an ambiguous
 * acknowledgement keeps the original text and time. The opening turn is stored
 * only while the conversation is still empty.
 */
export async function saveMessage(
  session: VaultSession,
  chat: Chat,
  key: CryptoKey,
  id: string,
  role: 'user' | 'assistant',
  text: string,
): Promise<void> {
  const found = await session.reader.messages(chat.id)
  if (!found || chat.userId !== session.uid || (found.conversation.localModelId ?? null) !== null) {
    throw new Error('Conversation unavailable')
  }
  if (found.messages.some((m) => m.id === id)) return
  if (id === 'opening' && found.messages.length > 0) return
  const previous = Math.max(found.conversation.updatedAtMs, ...found.messages.map((m) => m.atMs))
  const atMs = Math.max(session.now(), previous + 1)
  await session.engine.enqueue([
    {
      kind: 'appendMessages',
      conversationId: chat.id,
      messages: [await buildMessage(id, role, text, atMs, key)],
      ...(id === 'opening' ? { onlyIfEmpty: true } : {}),
    },
  ])
}
