import { collection, getDocs, where, orderBy, limit, query, doc, Timestamp, getDocsFromServer, runTransaction } from 'firebase/firestore'
import { auth, db } from '@/lib/firebase'
import { getCachedDEK } from '@/lib/crypto/dek'
import { encryptField, openField } from '@/lib/crypto/envelope'
import { AAD } from '@/lib/crypto/aad'
import { decodeChat, decodeEntry, decodeMessage } from './codec'
import { getEntry } from './journals'
import type { Chat } from './models'

export function checkOwner(chat: Chat, key: CryptoKey | null): asserts key is CryptoKey {
  if (!key || getCachedDEK() !== key || auth.currentUser?.uid !== chat.userId || chat.localModelID !== undefined) {
    throw new Error('Conversation owner or key changed')
  }
}

export async function focalEntryContext(chat: Chat, key: CryptoKey | null) {
  checkOwner(chat, key)
  if (!chat.journalId) return undefined
  const focal = await getEntry(chat.journalId)
  checkOwner(chat, key)
  return focal?.userId === chat.userId ? focal.content.slice(0, 1000) : undefined
}

export async function openingContext(chat: Chat, key: CryptoKey | null) {
  checkOwner(chat, key)
  const owner = where('userId', '==', chat.userId)
  const [journals, chats, facts, focal] = await Promise.all([
    getDocs(query(collection(db, 'journals'), owner, orderBy('createdAt', 'desc'), limit(4))),
    getDocs(query(collection(db, 'chats'), owner, orderBy('lastMessageAt', 'desc'), limit(5))),
    getDocs(query(collection(db, 'userFacts', chat.userId, 'facts'), where('status', '==', 'active'))),
    focalEntryContext(chat, key),
  ])
  checkOwner(chat, key)
  const cutoff = Date.now() - 7 * 86400_000
  const threads: string[] = []
  for (const document of journals.docs) {
    const entry = await decodeEntry(document.id, document.data(), key)
    if (entry?.userId === chat.userId && entry.createdAt.getTime() >= cutoff) {
      threads.push('Journal: ' + entry.content.slice(0, 240))
    }
  }
  for (const document of chats.docs) {
    const prior = await decodeChat(document.id, document.data(), key)
    if (prior.id === chat.id || prior.userId !== chat.userId || prior.localModelID !== undefined ||
      prior.lastMessageAt.getTime() < cutoff) continue
    const messages = await getDocs(query(collection(document.ref, 'messages'), orderBy('createdAt', 'desc'), limit(6)))
    for (const message of messages.docs) {
      if (message.data().role !== 'user') continue
      const turn = await decodeMessage(message.id, message.data(), key)
      if (turn?.text) {
        threads.push(prior.kind + ': ' + turn.text.slice(0, 240))
        break
      }
    }
  }
  const memories = await Promise.all(facts.docs.map(async document => {
    const data = document.data()
    try {
      const importance = data.meta
        ? JSON.parse(await openField(key, data.meta, 'userFacts.meta')).importance
        : (data.userAuthored === true ? 8 : 5)
      if (typeof importance !== 'number' || importance < 7) return null
      return { importance, statement: await openField(key, data.statement, 'userFacts.statement') }
    } catch {
      return null
    }
  }))
  checkOwner(chat, key)
  return {
    recentThreads: threads.join('\n'),
    memoryContext: memories.filter(memory => memory !== null)
      .sort((a, b) => b.importance - a.importance)
      .slice(0, 5).map(memory => memory.statement.slice(0, 240)).join('\n'),
    focalEntry: focal,
  }
}

/** Fail closed when a required turn cannot be restored from the server. */
export async function readHistory(chat: Chat, key: CryptoKey | null) {
  checkOwner(chat, key)
  const snapshot = await getDocsFromServer(query(collection(db, 'chats', chat.id, 'messages'), orderBy('createdAt')))
  const messages = await Promise.all(snapshot.docs.map(message => decodeMessage(message.id, message.data(), key)))
  checkOwner(chat, key)
  return messages.map(message => {
    if (!message) throw new Error('The full conversation could not be restored')
    return message
  })
}

/** Preserve the original timestamp and text after a retry or ambiguous acknowledgement. */
export async function saveMessage(chat: Chat, key: CryptoKey | null, id: string, role: 'user' | 'assistant', text: string) {
  checkOwner(chat, key)
  const parent = doc(db, 'chats', chat.id)
  const ref = doc(parent, 'messages', id)
  const sealed = await encryptField(key, text, AAD.messagesText)
  await runTransaction(db, async transaction => {
    const [stored, existing] = await Promise.all([transaction.get(parent), transaction.get(ref)])
    checkOwner(chat, key)
    if (!stored.exists() || stored.data().userId !== chat.userId || 'localModelID' in stored.data()) {
      throw new Error('Conversation unavailable')
    }
    if (existing.exists()) return
    // A new web chat starts with matching creation/activity timestamps. Any
    // intervening turn advances lastMessageAt and wins over a delayed opener.
    const previous = stored.data().lastMessageAt
    if (id === 'opening' && !stored.data().createdAt?.isEqual(previous)) return
    const createdAt = Timestamp.fromMillis(Math.max(Date.now(), (previous?.toMillis() ?? 0) + 1))
    transaction.set(ref, { text: sealed, role, createdAt })
    transaction.update(parent, { lastMessageAt: createdAt })
  })
}
