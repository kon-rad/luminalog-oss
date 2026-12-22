import { getCachedDEK } from '@/lib/crypto/dek'
import { auth } from '@/lib/firebase'
import { apiPost } from '@/lib/api/client'
import type { Chat, ChatMessage } from '@/lib/firestore/models'
import * as vaultChats from '@/lib/vault/repo/chats'
import * as vaultConversation from '@/lib/vault/repo/conversation'
import { vaultRoute } from './runtime'

export function checkOwner(chat: Chat, key: CryptoKey | null): asserts key is CryptoKey {
  if (!key || getCachedDEK() !== key || auth.currentUser?.uid !== chat.userId || chat.localModelID !== undefined) {
    throw new Error('Conversation owner or key changed')
  }
}

const vaultDeps: vaultConversation.ConversationDeps = {
  displayName: async () => auth.currentUser?.displayName ?? '',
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
): ReturnType<typeof vaultConversation.conversationContext> {
  return vaultRoute(
    (session) => {
      checkOwner(chat, key)
      return vaultConversation.conversationContext(session, vaultDeps, chat, key, message, history)
    },
  )
}

/** Fail closed when a required turn cannot be restored. */
export function readHistory(chat: Chat, key: CryptoKey | null): Promise<ChatMessage[]> {
  return vaultRoute(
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
  return vaultRoute(
    (session) => {
      checkOwner(chat, key)
      return vaultChats.saveMessage(session, chat, key, id, role, text)
    },
  )
}
