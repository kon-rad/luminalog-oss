// Conversations and messages, whichever store the account is on. Same names,
// parameters and results as `lib/firestore/chats.ts`. `getChat` and
// `loadMoreChats` are new: the first replaces the document read the chat page
// does itself, the second asks a vault timeline for its next page.

import { doc, getDoc } from 'firebase/firestore'
import { db } from '@/lib/firebase'
import { getCachedDEK } from '@/lib/crypto/dek'
import { decodeChat } from '@/lib/firestore/codec'
import * as firestoreChats from '@/lib/firestore/chats'
import type { Chat, ChatMessage } from '@/lib/firestore/models'
import * as vaultChats from '@/lib/vault/repo/chats'
import { route, routeStream } from './runtime'

export type { CreateChatInput } from '@/lib/firestore/chats'

export const createChat = (input: firestoreChats.CreateChatInput = {}): Promise<string> =>
  route(
    () => firestoreChats.createChat(input),
    (session) => vaultChats.createChat(session, input),
  )

/** Only the tab that created a chat may start its opening turn. True once, for that tab. */
export function takeFreshTextChat(id: string, uid: string): boolean {
  // A chat is created through exactly one of the two modules, so at most one of them knows it.
  return firestoreChats.takeFreshTextChat(id, uid) || vaultChats.takeFreshTextChat(id, uid)
}

/** One conversation, decoded. `null` when it does not exist. The caller checks the owner. */
export const getChat = (chatId: string): Promise<Chat | null> =>
  route(
    async () => {
      const dek = getCachedDEK()
      if (!dek) throw new Error('requireDEK: no encryption key loaded')
      const snap = await getDoc(doc(db, 'chats', chatId))
      return snap.exists() ? decodeChat(chatId, snap.data(), dek) : null
    },
    (session) => vaultChats.getChat(session, chatId),
  )

export const streamChats = (
  uid: string,
  onData: (chats: Chat[]) => void,
  onError?: (e: unknown) => void,
): (() => void) =>
  routeStream(
    () => firestoreChats.streamChats(uid, onData, onError),
    (session) => vaultChats.streamChats(session, uid, onData, onError),
    onError,
  )

/** Show the next page of conversations. False on Firestore, whose stream holds all of them. */
export const loadMoreChats = (): Promise<boolean> =>
  route(
    () => false,
    (session) => vaultChats.loadMoreChats(session),
  )

export const streamMessages = (
  chatId: string,
  onData: (messages: ChatMessage[]) => void,
  onError?: (e: unknown) => void,
): (() => void) =>
  routeStream(
    () => firestoreChats.streamMessages(chatId, onData, onError),
    (session) => vaultChats.streamMessages(session, chatId, onData, onError),
    onError,
  )

export const updateChatTitle = (chatId: string, title: string): Promise<void> =>
  route(
    () => firestoreChats.updateChatTitle(chatId, title),
    (session) => vaultChats.updateChatTitle(session, chatId, title),
  )

export const deleteChat = (chatId: string): Promise<void> =>
  route(
    () => firestoreChats.deleteChat(chatId),
    (session) => vaultChats.deleteChat(session, chatId),
  )
