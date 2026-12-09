import { db } from '../middleware/firebaseAuth'

/** Route provenance is determined by the authenticated chat record, including for older clients. */
export async function hostedConversationSnapshot(uid: string, chatId: string, collection = 'chats') {
  if (!uid || typeof chatId !== 'string' || !chatId || chatId.includes('/')) return undefined
  const ref = db.collection(collection).doc(chatId)
  const [snapshot] = await db.getAll(ref, { fieldMask: ['userId', 'localModelID'] })
  const chat = snapshot.data()
  if (chat?.userId === uid && !Object.prototype.hasOwnProperty.call(chat, 'localModelID')) return snapshot
  return undefined
}

export async function permitsHostedConversation(uid: string, chatId: string, collection = 'chats'): Promise<boolean> {
  return (await hostedConversationSnapshot(uid, chatId, collection)) !== undefined
}
