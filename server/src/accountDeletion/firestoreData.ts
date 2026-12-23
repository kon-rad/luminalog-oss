import type { Firestore, Query, DocumentReference } from 'firebase-admin/firestore'

/** Account records known from the current source inventory. This list does not
 * cover historical collections, shared card-game records, providers or backups. */
export type OwnedQuery = { collection: string; ownerField: 'userId' | 'uid' | 'recipientUid' }
export function deletionFirestoreManifest(personaSuffix: string): { roots: string[]; queries: OwnedQuery[] } {
  if (!/^[_a-zA-Z0-9-]*$/.test(personaSuffix)) throw new Error('Invalid persona suffix')
  return {
    roots: ['users', 'userFacts', 'personaMemories', 'dailyReports', 'dailyEncouragements', 'creditAccounts'],
    queries: [
      { collection: 'journals', ownerField: 'userId' },
      { collection: 'chats', ownerField: 'userId' },
      { collection: `personaChats${personaSuffix}`, ownerField: 'userId' },
      { collection: 'vectors', ownerField: 'userId' },
      { collection: `personaFavorites${personaSuffix}`, ownerField: 'uid' },
      { collection: `personaConversationStats${personaSuffix}`, ownerField: 'uid' },
      { collection: 'usernames', ownerField: 'uid' },
      { collection: 'walletLinksSolana', ownerField: 'uid' },
      { collection: 'infoRequests', ownerField: 'recipientUid' },
      { collection: 'courseBadgeTokens', ownerField: 'uid' },
      { collection: 'revenuecatEvents', ownerField: 'uid' },
      { collection: 'usageEvents', ownerField: 'uid' },
      { collection: 'creditGrants', ownerField: 'uid' },
    ],
  }
}

function validateUID(uid: string) {
  if (!uid || uid.includes('/') || uid === '.' || uid === '..') throw new Error('Invalid account UID')
}

/** Remove each known account-owned subtree, including children of nonexistent
 * parent documents. Call only after fencing all writers. The API deliberately
 * reports no global completion: the manifest above is a partial inventory.
 *
 * This runs for every account, whichever store holds its journal. An account on
 * the vault can still own Firestore documents (service data under users/{uid},
 * and journal copies kept from before its migration), and all of them go here.
 * Its catalog rows and vault objects are removed by journalCatalogData.ts and the
 * media purge. */
export async function deleteOwnedFirestoreData(db: Firestore, uid: string, personaSuffix: string): Promise<void> {
  validateUID(uid)
  const manifest = deletionFirestoreManifest(personaSuffix)
  // Registry entries are ownership evidence for older orphaned ordinary-chat
  // messages. Do this before removing userFacts and never touch a live parent
  // owned by a different account. Writers must already be fully drained.
  const registry = await db.collection('userFacts').doc(uid).collection('graphSourceRegistry').limit(10001).get()
  if (registry.size > 10000) throw new Error('Chat registry limit exceeded')
  for (const item of registry.docs) {
    if (!item.id.startsWith('chat_')) continue
    const chatID = item.id.slice(5)
    if (!chatID || chatID.includes('/')) throw new Error('Invalid chat registry id')
    const chat = db.collection('chats').doc(chatID)
    await deleteRegisteredChatMessages(db, chat, uid)
  }
  // Participant docs are keyed by UID under each class, without an owner field.
  // listDocuments also finds missing class parents with surviving descendants.
  for (const course of await db.collection('courseBadges').listDocuments()) {
    await db.recursiveDelete(course.collection('participants').doc(uid))
  }
  for (const root of manifest.roots) await db.recursiveDelete(db.collection(root).doc(uid))
  for (const item of manifest.queries) {
    const query: Query = db.collection(item.collection).where(item.ownerField, '==', uid)
    for (let pageNumber = 0; pageNumber < 100; pageNumber++) {
      const page = await query.limit(100).get()
      if (page.empty) break
      for (const doc of page.docs) await deleteIfStillOwned(db, doc.ref, item.ownerField, uid)
    }
    if (!(await query.limit(1).get()).empty) throw new Error('Firestore cleanup page limit reached; retry')
  }
}

/** Read the parent and delete each message page atomically, so a chat claimed by
 * another account cannot appear between our ownership check and message delete. */
async function deleteRegisteredChatMessages(db: Firestore, chat: DocumentReference, uid: string): Promise<void> {
  for (let page = 0; page < 100; page++) {
    const status = await db.runTransaction(async tx => {
      const [parent, messages] = await Promise.all([tx.get(chat), tx.get(chat.collection('messages').limit(100))])
      if (parent.exists && parent.get('userId') !== uid) return 'protected'
      if (messages.empty) return 'done'
      for (const message of messages.docs) tx.delete(message.ref)
      return 'more'
    })
    if (status !== 'more') return
  }
  throw new Error('Chat message cleanup page limit reached; retry')
}

async function deleteIfStillOwned(db: Firestore, ref: DocumentReference, ownerField: string, uid: string): Promise<void> {
  // Recheck ownership before traversing. All writes for a deleting user must
  // already be fenced; this is not by itself a lock against admin writers.
  const current = await ref.get()
  if (!current.exists || current.get(ownerField) !== uid) return
  await db.recursiveDelete(ref)
}

/** Checks only the known manifest. Other stores require independent checks. */
export async function verifyOwnedFirestoreDataAbsent(db: Firestore, uid: string, personaSuffix: string): Promise<boolean> {
  validateUID(uid)
  const manifest = deletionFirestoreManifest(personaSuffix)
  for (const root of manifest.roots) {
    const ref = db.collection(root).doc(uid)
    if ((await ref.get()).exists || (await ref.listCollections()).length > 0) return false
  }
  for (const item of manifest.queries) {
    if (!(await db.collection(item.collection).where(item.ownerField, '==', uid).limit(1).get()).empty) return false
  }
  for (const course of await db.collection('courseBadges').listDocuments()) {
    const participant = course.collection('participants').doc(uid)
    if ((await participant.get()).exists || (await participant.listCollections()).length > 0) return false
  }
  return true
}
