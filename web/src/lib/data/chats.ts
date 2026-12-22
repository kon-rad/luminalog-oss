import type { CreateChatInput } from '@/lib/vault/repo/chats'
import type { Chat, ChatMessage } from '@/lib/firestore/models'
import * as vaultChats from '@/lib/vault/repo/chats'
import { vaultRoute, vaultStream } from './runtime'

export type { CreateChatInput } from '@/lib/vault/repo/chats'

export const createChat = (input: CreateChatInput = {}): Promise<string> =>
  vaultRoute(
    (session) => vaultChats.createChat(session, input),
  )

/** Only the tab that created a chat may start its opening turn. True once, for that tab. */
export function takeFreshTextChat(id: string, uid: string): boolean {
  return vaultChats.takeFreshTextChat(id, uid)
}

/** One conversation, decoded. `null` when it does not exist. The caller checks the owner. */
export const getChat = (chatId: string): Promise<Chat | null> =>
  vaultRoute(
    (session) => vaultChats.getChat(session, chatId),
  )

export const streamChats = (
  uid: string,
  onData: (chats: Chat[]) => void,
  onError?: (e: unknown) => void,
): (() => void) =>
  vaultStream(
    (session) => vaultChats.streamChats(session, uid, onData, onError),
    onError,
  )

/** Show the next page of conversations. */
export const loadMoreChats = (): Promise<boolean> =>
  vaultRoute(
    (session) => vaultChats.loadMoreChats(session),
  )

export const streamMessages = (
  chatId: string,
  onData: (messages: ChatMessage[]) => void,
  onError?: (e: unknown) => void,
): (() => void) =>
  vaultStream(
    (session) => vaultChats.streamMessages(session, chatId, onData, onError),
    onError,
  )

export const updateChatTitle = (chatId: string, title: string): Promise<void> =>
  vaultRoute(
    (session) => vaultChats.updateChatTitle(session, chatId, title),
  )

export const deleteChat = (chatId: string): Promise<void> =>
  vaultRoute(
    (session) => vaultChats.deleteChat(session, chatId),
  )
