// What a chat turn reads and writes, whichever store the account is on. Same
// names, parameters and results as `lib/firestore/chatOpening.ts`.

import { doc, getDoc } from 'firebase/firestore'
import { auth, db } from '@/lib/firebase'
import { apiPost } from '@/lib/api/client'
import * as firestoreConversation from '@/lib/firestore/chatOpening'
import type { Chat, ChatMessage } from '@/lib/firestore/models'
import * as vaultChats from '@/lib/vault/repo/chats'
import * as vaultConversation from '@/lib/vault/repo/conversation'
import { route } from './runtime'

/**
 * The same assertion on both backends: the signed-in user owns the chat, the
 * session key is the one the turn started with, and the chat is a hosted one.
 */
export const checkOwner: typeof firestoreConversation.checkOwner = firestoreConversation.checkOwner

const vaultDeps: vaultConversation.ConversationDeps = {
  // The display name is identity data and stays in `users/{uid}`.
  displayName: async () => {
    const uid = auth.currentUser?.uid
    if (!uid) return ''
    const name = (await getDoc(doc(db, 'users', uid))).data()?.displayName
    return typeof name === 'string' ? name : ''
  },
  search: async (queryText) => {
    const result = await apiPost<{ hits: { entryId: string; chunkIndex: number }[] }>(
      '/api/rag/search',
      { queryText, topK: 5 },
      AbortSignal.timeout(1500),
    )
    return Array.isArray(result?.hits) ? result.hits : []
  },
}

export function conversationContext(
  chat: Chat,
  key: CryptoKey | null,
  message?: string,
  history: ChatMessage[] = [],
): ReturnType<typeof firestoreConversation.conversationContext> {
  return route(
    () => firestoreConversation.conversationContext(chat, key, message, history),
    (session) => {
      checkOwner(chat, key)
      return vaultConversation.conversationContext(session, vaultDeps, chat, key, message, history)
    },
  )
}

/** Fail closed when a required turn cannot be restored. */
export function readHistory(chat: Chat, key: CryptoKey | null): Promise<ChatMessage[]> {
  return route(
    () => firestoreConversation.readHistory(chat, key),
    (session) => {
      checkOwner(chat, key)
      return vaultConversation.readHistory(session, chat, key)
    },
  )
}

/** Preserve the original timestamp and text after a retry or ambiguous acknowledgement. */
export function saveMessage(
  chat: Chat,
  key: CryptoKey | null,
  id: string,
  role: 'user' | 'assistant',
  text: string,
): Promise<void> {
  return route(
    () => firestoreConversation.saveMessage(chat, key, id, role, text),
    (session) => {
      checkOwner(chat, key)
      return vaultChats.saveMessage(session, chat, key, id, role, text)
    },
  )
}
