import { collection, getDoc, getDocFromServer, getDocs, where, orderBy, limit, query, doc, Timestamp, getDocsFromServer, runTransaction, increment } from 'firebase/firestore'
import { auth, db } from '@/lib/firebase'
import { getCachedDEK } from '@/lib/crypto/dek'
import { encryptField, openField, openFieldSafe } from '@/lib/crypto/envelope'
import { AAD, PROFILE_DETAIL_KEYS } from '@/lib/crypto/aad'
import { decodeChat, decodeEntry, decodeMessage } from './codec'
import { chatRegistryRef } from './graphSourceRegistry'
import { getEntriesByIds, getEntry } from './journals'
import type { Chat, ChatMessage, JournalEntry } from './models'
import { formatConversationRecords, type ContextEntry } from '@/lib/ai/model1'
import { tokenize } from '@/lib/ai/entryRetriever'
import { passages } from '@/lib/ai/passages'
import { searchChunks, type ChunkHit } from '@/lib/api/ai'

export function checkOwner(chat: Chat, key: CryptoKey | null): asserts key is CryptoKey {
  if (!key || getCachedDEK() !== key || auth.currentUser?.uid !== chat.userId || chat.localModelID !== undefined) {
    throw new Error('Conversation owner or key changed')
  }
}

async function focalEntryContext(chat: Chat, key: CryptoKey | null) {
  checkOwner(chat, key)
  if (chat.mirrorId) {
    const date = /^(\d{4}-\d{2}-\d{2})_(morning|afternoon|evening)$/.exec(chat.mirrorId)
    if (!date) return undefined
    const [echo, inputs] = await Promise.all([
      getDoc(doc(db, 'dailyEncouragements', chat.userId, 'messages', chat.mirrorId)),
      getDoc(doc(db, 'dailyEncouragements', chat.userId, 'inputs', date[1])),
    ])
    checkOwner(chat, key)
    const reflection = await openFieldSafe(key, echo.data()?.text, 'dailyEncouragements.text')
    if (!reflection) return undefined
    let text = `Mirror reflection (${date[1]}, ${date[2]}):\n${reflection}`
    const sources = await openFieldSafe(key, inputs.data()?.sources, 'dailyEncouragementInputs.sources')
    if (sources) {
      try {
        const rows: unknown = JSON.parse(sources)
        if (Array.isArray(rows)) {
          for (const row of rows) {
            if (typeof row?.title === 'string' && typeof row?.content === 'string') {
              text += '\n\n' + row.title + '\n' + row.content
            }
          }
        }
      } catch { /* Older or unreadable source snapshots still have the reflection. */ }
    }
    return text
  }
  if (!chat.journalId) return undefined
  const focal = await getEntry(chat.journalId)
  checkOwner(chat, key)
  return focal?.userId === chat.userId ? focal.content.slice(0, 1000) : undefined
}

function transcript(turns: ChatMessage[]) {
  return turns.filter(turn => turn.text.trim()).map(turn =>
    (turn.role === 'user' ? 'User: ' : 'Argo: ') + turn.text.trim()).join('\n')
}

/** Passages the server ranked for this turn, or '' when there are none.
 * A failure, a timeout, a refusal (plan or consent) and an unavailable service
 * all omit retrieved passages: nothing is ranked locally in their place. */
async function retrievePassages(chat: Chat, key: CryptoKey, queryText: string, entries: ContextEntry[]) {
  if (!queryText.trim() || typeof Intl.Segmenter !== 'function') return ''
  const byID = new Map(entries.map(entry => [entry.id, entry]))
  let hits: ChunkHit[]
  try {
    const result = await searchChunks(
      { queryText, topK: 5, scope: 'conversation', excludeThreadId: chat.id }, AbortSignal.timeout(1500),
    )
    hits = result.available ? result.hits.slice(0, 5) : []
  } catch {
    hits = []
  }
  checkOwner(chat, key)
  // Hit ids may point beyond the recent context already loaded. Fetch only
  // those entries, in one batch, and check each against this owner.
  const missing = hits.map(hit => hit.entryId).filter(id => !id.startsWith('chat:') && !byID.has(id))
  const none = new Map<string, JournalEntry>()
  const fetched = missing.length ? await getEntriesByIds(missing).catch(() => none) : none
  checkOwner(chat, key)
  const matches: ContextEntry[] = []
  for (const hit of hits) {
    checkOwner(chat, key)
    let entry = byID.get(hit.entryId)
    if (hit.entryId.startsWith('chat:')) {
      const id = hit.entryId.slice(5)
      if (!id || id === chat.id) continue
      const ref = doc(db, 'chats', id)
      const snapshot = await getDoc(ref).catch(() => null)
      const data = snapshot?.data()
      if (!data || data.userId !== chat.userId || 'localModelID' in data) continue
      const prior = await decodeChat(id, data, key)
      checkOwner(chat, key)
      const messages = await getDocs(query(collection(ref, 'messages'), orderBy('createdAt'))).catch(() => null)
      if (!messages) continue
      const turns = await Promise.all(messages.docs.map(m => decodeMessage(m.id, m.data(), key)))
      if (turns.some(turn => turn === null)) continue
      entry = { id: hit.entryId, type: prior.kind, title: prior.title, createdAt: prior.createdAt,
        content: transcript(turns.filter(turn => turn !== null)) }
    } else if (!entry) {
      const journal = fetched.get(hit.entryId)
      if (journal?.userId !== chat.userId) continue
      entry = journal
    }
    const passage = passages(entry.content)[hit.chunkIndex]
    if (passage) matches.push({ ...entry, content: passage })
  }
  return formatConversationRecords(matches, 'excerpt')
}

export async function conversationContext(chat: Chat, key: CryptoKey | null, message?: string, history: ChatMessage[] = []) {
  checkOwner(chat, key)
  const owner = where('userId', '==', chat.userId)
  const [journals, chats, facts, focal, user] = await Promise.all([
    getDocs(query(collection(db, 'journals'), owner, orderBy('createdAt', 'desc'), limit(120))),
    getDocs(query(collection(db, 'chats'), owner, orderBy('lastMessageAt', 'desc'), limit(6))),
    getDocs(query(collection(db, 'userFacts', chat.userId, 'facts'), where('status', '==', 'active'))),
    focalEntryContext(chat, key),
    getDoc(doc(db, 'users', chat.userId)),
  ])
  checkOwner(chat, key)
  const data = user.data()
  const bio = await openFieldSafe(key, data?.biography, AAD.usersBiography)
  const profile: Record<string, string> = {}
  for (const field of PROFILE_DETAIL_KEYS) {
    const value = await openFieldSafe(key, data?.profileDetails?.[field], AAD.usersProfileDetail(field))
    if (value) profile[field] = value
  }
  const now = new Date()
  const cutoff = now.getTime() - 7 * 86400_000
  const threads: string[] = []
  const entries: ContextEntry[] = []
  for (const document of journals.docs) {
    const entry = await decodeEntry(document.id, document.data(), key)
    if (!entry || entry.userId !== chat.userId) continue
    entries.push(entry)
    if (entry.createdAt.getTime() >= cutoff && threads.length < 4) {
      threads.push('Journal: ' + entry.content.slice(0, 240))
    }
  }
  // Select journal entries before adding prior chats to the retrieval corpus.
  const latestEntries = entries.sort((a, b) => b.createdAt.getTime() - a.createdAt.getTime()).slice(0, 3)
  for (const document of chats.docs) {
    const prior = await decodeChat(document.id, document.data(), key)
    if (prior.id === chat.id || prior.userId !== chat.userId || prior.localModelID !== undefined) continue
    checkOwner(chat, key)
    const messages = await getDocs(query(collection(document.ref, 'messages'), orderBy('createdAt', 'desc'), limit(8)))
    const turns = await Promise.all(messages.docs.map(m => decodeMessage(m.id, m.data(), key)))
    const latest = turns.find(turn => turn?.role === 'user' && turn.text.trim())
    if (!latest) continue
    if (latest.createdAt.getTime() >= cutoff && threads.length < 8) {
      threads.push(prior.kind + ': ' + latest.text.slice(0, 240))
    }
    entries.push({
      id: 'chat:' + prior.id, type: prior.kind, title: prior.title, createdAt: prior.createdAt,
      content: transcript(turns.filter(turn => turn !== null).reverse()),
    })
  }
  const queryText = message === undefined
    ? (focal ?? latestEntries.map(item => item.content).join('\n')).slice(-2000)
    : [...history.filter(turn => turn.role === 'assistant').slice(-2).map(turn => turn.text), message].join(' ').slice(-2000)
  const queryTerms = tokenize(queryText)
  const memories = await Promise.all(facts.docs.map(async document => {
    const data = document.data()
    try {
      const importance = data.meta
        ? JSON.parse(await openField(key, data.meta, 'userFacts.meta')).importance
        : (data.userAuthored === true ? 8 : 5)
      if (typeof importance !== 'number' || (message === undefined && importance < 7)) return null
      const statement = await openField(key, data.statement, 'userFacts.statement')
      const subject = await openFieldSafe(key, data.subject, 'userFacts.subject')
      const matches = message === undefined ? 0 : [...tokenize(subject + ' ' + statement)].filter(term => queryTerms.has(term)).length
      return { importance, statement, matches }
    } catch {
      return null
    }
  }))
  checkOwner(chat, key)
  const parent = await getDocFromServer(doc(db, 'chats', chat.id))
  checkOwner(chat, key)
  const route = parent.data()
  if (!route || route.userId !== chat.userId || 'localModelID' in route) throw new Error('Conversation unavailable')
  const journalContext = await retrievePassages(chat, key, queryText, entries)
  checkOwner(chat, key)
  return {
    now: now.toString(), name: typeof data?.displayName === 'string' ? data.displayName : '', bio, profile,
    todayContext: formatConversationRecords(latestEntries, 'full'), journalContext,
    recentThreads: threads.join('\n'),
    memoryContext: memories.filter(memory => memory !== null)
      .sort((a, b) => b.matches - a.matches || b.importance - a.importance)
      .slice(0, 3).map(memory => memory.statement.slice(0, 240)).join('\n'),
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
  const registry = chatRegistryRef(db, chat.userId, chat.id)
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
    transaction.update(parent, { lastMessageAt: createdAt, graphSourceGeneration: increment(1) })
    transaction.update(registry, { generation: increment(1), deleted: false })
  })
}
