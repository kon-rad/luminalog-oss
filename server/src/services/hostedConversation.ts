import { db } from '../middleware/firebaseAuth'

/** Route provenance is determined by the authenticated chat record, including for older clients. */
export async function permitsHostedConversation(uid: string, chatId: string): Promise<boolean> {
  if (!uid || typeof chatId !== 'string' || !chatId || chatId.includes('/')) return false
  const ref = db.collection('chats').doc(chatId)
  const [snapshot] = await db.getAll(ref, { fieldMask: ['userId', 'localModelID'] })
  const chat = snapshot.data()
  return chat?.userId === uid && !Object.prototype.hasOwnProperty.call(chat, 'localModelID')
}
