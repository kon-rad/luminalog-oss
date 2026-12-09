import { doc, type DocumentReference, type Firestore } from 'firebase/firestore'

const USER_FACTS_COLLECTION = 'userFacts'
const REGISTRY_SUBCOLLECTION = 'graphSourceRegistry'

export function journalRegistryRef(
  db: Firestore,
  uid: string,
  journalId: string,
): DocumentReference {
  return doc(db, USER_FACTS_COLLECTION, uid, REGISTRY_SUBCOLLECTION, `journal_${journalId}`)
}

export function chatRegistryRef(
  db: Firestore,
  uid: string,
  chatId: string,
): DocumentReference {
  return doc(db, USER_FACTS_COLLECTION, uid, REGISTRY_SUBCOLLECTION, `chat_${chatId}`)
}

export function newGraphSourceIncarnation(): string {
  return crypto.randomUUID().toLowerCase()
}
