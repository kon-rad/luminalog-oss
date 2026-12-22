import { db } from '../middleware/firebaseAuth'
import { vaultCatalog, accountBackend, isLocalModelConversation, vaultConversation } from './vault/accountBackend'

/** Temporary turns have no parent record. Reserve a separate UUID namespace
 * and reject collisions, deleted vault records and any unresolved backend. */
export async function permitsTemporaryCompanion(uid: string, id: string, persona: unknown): Promise<boolean> {
  if (!uid || typeof persona !== 'string' || !/^[a-z0-9-]{1,80}$/.test(persona) ||
      !/^temporary-companion-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(id)) return false
  try {
    if (await accountBackend(uid) === 'vault') {
      const catalog = await vaultCatalog()
      return !!catalog && (await catalog.getItems(uid, [id])).length === 0
    }
    const [existing] = await db.getAll(db.collection('chats').doc(id), { fieldMask: ['userId'] })
    return !existing.exists
  } catch { return false }
}

/** Route provenance is determined by the authenticated chat record, including for older clients. */
export async function hostedConversationSnapshot(uid: string, chatId: string, collection = 'chats') {
  if (!uid || typeof chatId !== 'string' || !chatId || chatId.includes('/')) return undefined
  const ref = db.collection(collection).doc(chatId)
  const [snapshot] = await db.getAll(ref, { fieldMask: ['userId', 'localModelID'] })
  const chat = snapshot.data()
  if (chat?.userId === uid && !Object.prototype.hasOwnProperty.call(chat, 'localModelID')) return snapshot
  return undefined
}

/**
 * An opaque value that identifies one permitted hosted conversation, or undefined
 * when hosted processing is refused. It changes when the conversation is deleted
 * and created again under the same ID, so a voice call token can be bound to it.
 *
 * Firestore account: the chat document, as before (one masked document read).
 * Vault account: the catalog item of the conversation and its flags. No Firestore
 * read. A conversation the catalog does not know, a deleted one, or one flagged
 * for an on-device model is refused, the same way a missing or marked Firestore
 * document is. If the catalog cannot be read the answer is "refused": the check
 * never falls back to Firestore for an account it cannot place.
 */
export async function hostedConversationBinding(uid: string, chatId: string, collection = 'chats'): Promise<string | undefined> {
  if (!uid || typeof chatId !== 'string' || !chatId || chatId.includes('/')) return undefined
  let backend: 'firestore' | 'vault'
  try {
    backend = await accountBackend(uid)
  } catch (err) {
    console.error('[hostedConversation] catalog unavailable, refusing:', (err as any)?.name ?? 'Error')
    return undefined
  }
  if (backend === 'vault') {
    try {
      const item = await vaultConversation(uid, chatId)
      if (!item || isLocalModelConversation(item)) return undefined
      return `vault:${item.createdAtMs}`
    } catch (err) {
      console.error('[hostedConversation] catalog read failed, refusing:', (err as any)?.name ?? 'Error')
      return undefined
    }
  }
  const snapshot = await hostedConversationSnapshot(uid, chatId, collection)
  if (!snapshot) return undefined
  const created = (snapshot as any).createTime
  // A snapshot always carries a create time. The fallback keeps "permitted"
  // distinct from "refused" for a test double that has none.
  return created ? `${created.seconds}:${created.nanoseconds}` : 'firestore'
}

export async function permitsHostedConversation(uid: string, chatId: string, collection = 'chats'): Promise<boolean> {
  return (await hostedConversationBinding(uid, chatId, collection)) !== undefined
}
