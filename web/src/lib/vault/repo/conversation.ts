// What a chat turn needs from the journal on a vault account: the context
// handed to the model and the stored history. The counterpart of
// `conversationContext` and `readHistory` in `lib/firestore/chatOpening.ts`,
// with the same result shape and the same owner and key checks.
//
// Reads use the catalog and the session caches: at most six timeline pages
// (120 entries) and one page of conversations, each resolved in one batch and
// kept for the session, so later turns of the same chat cost no storage reads.

import { isConversation, type ConversationRecord, type VaultRecord } from '@argo/vault'
import { topKByKeyword, tokenize } from '@/lib/ai/entryRetriever'
import { formatConversationRecords, type ContextEntry } from '@/lib/ai/model1'
import { PROFILE_DETAIL_KEYS } from '@/lib/crypto/aad'
import { openFieldSafe } from '@/lib/crypto/envelope'
import type { Chat, ChatMessage } from '@/lib/firestore/models'
import { getChat, listMessages } from './chats'
import { getEntry } from './journals'
import { listMemories } from './memories'
import { getPersonalProfile } from './profile'
import { getEncouragement, getMirrorInputs } from './reports'
import { TimelineFeed } from './live'
import { decodeConversationRecord, decodeEntryRecord } from './recordCodec'
import type { VaultSession } from './session'

/**
 * The turn must still belong to this session's account and key, and to a hosted
 * conversation. A closed session (sign-out, another account) fails every check.
 */
function ownerCheck(session: VaultSession) {
  return function checkOwner(chat: Chat, key: CryptoKey | null): asserts key is CryptoKey {
    let current: CryptoKey | null = null
    try {
      current = session.dek()
    } catch {
      current = null
    }
    if (!key || current !== key || session.disposed || session.uid !== chat.userId || chat.localModelID !== undefined) {
      throw new Error('Conversation owner or key changed')
    }
  }
}

const CONTEXT_ENTRY_PAGES = 6
const CONTEXT_CHATS = 6

export interface ConversationDeps {
  /** The display name from `users/{uid}`, which stays in Firestore. */
  displayName: () => Promise<string>
  /** `POST /api/rag/search`. Failures mean "no hits". */
  search: (queryText: string) => Promise<{ entryId: string; chunkIndex: number }[]>
}

async function focalEntryContext(session: VaultSession, chat: Chat, key: CryptoKey | null) {
  const checkOwner: ReturnType<typeof ownerCheck> = ownerCheck(session)
  checkOwner(chat, key)
  if (chat.mirrorId) {
    const date = /^(\d{4}-\d{2}-\d{2})_(morning|afternoon|evening)$/.exec(chat.mirrorId)
    if (!date) return undefined
    const [echo, inputs] = await Promise.all([
      getEncouragement(session, chat.mirrorId),
      getMirrorInputs(session, date[1]!),
    ])
    checkOwner(chat, key)
    const reflection = echo?.fields.text
    if (!reflection) return undefined
    let text = `Mirror reflection (${date[1]}, ${date[2]}):\n${reflection}`
    const sources = inputs?.fields.sources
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
      } catch {
        /* Older or unreadable source snapshots still have the reflection. */
      }
    }
    return text
  }
  if (!chat.journalId) return undefined
  const focal = await getEntry(session, chat.journalId)
  checkOwner(chat, key)
  return focal?.userId === chat.userId ? focal.content.slice(0, 1000) : undefined
}

/** Query chunks use JournalChunker v1's 600 graphemes with 100 overlapping. */
function passages(content: string): string[] {
  if (!content.trim()) return []
  const chars =
    typeof Intl.Segmenter === 'function'
      ? Array.from(new Intl.Segmenter().segment(content), (part) => part.segment)
      : Array.from(content)
  const chunks: string[] = []
  for (let i = 0; i < chars.length; i += 500) {
    chunks.push(chars.slice(i, i + 600).join(''))
    if (i + 600 >= chars.length) break
  }
  return chunks
}

function transcript(turns: ChatMessage[]) {
  return turns
    .filter((turn) => turn.text.trim())
    .map((turn) => (turn.role === 'user' ? 'User: ' : 'Argo: ') + turn.text.trim())
    .join('\n')
}

async function retrievePassages(
  session: VaultSession,
  deps: ConversationDeps,
  chat: Chat,
  key: CryptoKey,
  queryText: string,
  entries: ContextEntry[],
) {
  const checkOwner: ReturnType<typeof ownerCheck> = ownerCheck(session)
  const byID = new Map(entries.map((entry) => [entry.id, entry]))
  // Server hit ids may point beyond the recent fallback corpus. Resolve each
  // against this owner and key before accepting its grapheme-based chunk index.
  if (queryText.trim() && typeof Intl.Segmenter === 'function') {
    const hits = await deps.search(queryText).catch(() => [])
    checkOwner(chat, key)
    const matches: ContextEntry[] = []
    for (const hit of (Array.isArray(hits) ? hits : []).slice(0, 5)) {
      if (
        typeof hit?.entryId !== 'string' ||
        hit.entryId.includes('/') ||
        !Number.isSafeInteger(hit.chunkIndex) ||
        hit.chunkIndex < 0
      ) {
        continue
      }
      checkOwner(chat, key)
      let entry = byID.get(hit.entryId)
      if (hit.entryId.startsWith('chat:')) {
        const id = hit.entryId.slice(5)
        if (!id || id === chat.id) continue
        const prior = await getChat(session, id).catch(() => null)
        if (!prior || prior.personaId || prior.localModelID !== undefined) continue
        checkOwner(chat, key)
        const turns = await listMessages(session, id, true).catch(() => null)
        if (!turns) continue
        entry = { id: hit.entryId, type: prior.kind, title: prior.title, createdAt: prior.createdAt, content: transcript(turns) }
      } else if (!entry) {
        const journal = await getEntry(session, hit.entryId).catch(() => null)
        if (!journal || journal.userId !== chat.userId) continue
        entry = journal
      }
      const passage = passages(entry.content)[hit.chunkIndex]
      if (passage) matches.push({ ...entry, content: passage })
    }
    if (matches.length) return formatConversationRecords(matches, 'excerpt')
  }
  const ranked = topKByKeyword(5, queryText, entries)
  return formatConversationRecords(
    ranked.map(({ entry }) => {
      const original = byID.get(entry.id)!
      const parts = passages(original.content)
      const best = topKByKeyword(
        1,
        queryText,
        parts.map((content, index) => ({
          id: String(index).padStart(8, '0'),
          title: '',
          createdAt: original.createdAt,
          content,
        })),
      )[0]
      return { ...original, content: best?.entry.content ?? '' }
    }),
    'excerpt',
  )
}

export async function conversationContext(
  session: VaultSession,
  deps: ConversationDeps,
  chat: Chat,
  key: CryptoKey | null,
  message?: string,
  history: ChatMessage[] = [],
) {
  const checkOwner: ReturnType<typeof ownerCheck> = ownerCheck(session)
  checkOwner(chat, key)
  if (chat.personaId || chat.id.startsWith('companion-')) throw new Error('Companion context is isolated')
  const entryFeed = new TimelineFeed(session, 'entry')
  entryFeed.pages = CONTEXT_ENTRY_PAGES
  const chatFeed = new TimelineFeed(session, 'conversation')
  const [journals, chats, facts, focal, name, personal] = await Promise.all([
    entryFeed.load(),
    chatFeed.load(),
    listMemories(session, 'active'),
    focalEntryContext(session, chat, key),
    deps.displayName().catch(() => ''),
    getPersonalProfile(session),
  ])
  checkOwner(chat, key)
  const bio = personal.biography ?? ''
  const profile: Record<string, string> = {}
  for (const field of PROFILE_DETAIL_KEYS) {
    const value = await openFieldSafe(key, personal.profileDetails?.[field], `users.profileDetails.${field}`)
    if (value) profile[field] = value
  }
  const now = new Date()
  const cutoff = now.getTime() - 7 * 86400_000
  const threads: string[] = []
  const entries: ContextEntry[] = []
  for (const record of journals) {
    if (record.t !== 'entry') continue
    const entry = await session.decode(record, () => decodeEntryRecord(session.uid, record as never, key))
    if (!entry || entry.userId !== chat.userId) continue
    entries.push(entry)
    if (entry.createdAt.getTime() >= cutoff && threads.length < 4) {
      threads.push('Journal: ' + entry.content.slice(0, 240))
    }
  }
  // Select journal entries before adding prior chats to the retrieval corpus.
  const latestEntries = entries.sort((a, b) => b.createdAt.getTime() - a.createdAt.getTime()).slice(0, 3)
  const recent = chats
    .filter((r): r is ConversationRecord => isConversation(r as VaultRecord))
    .sort((a, b) => b.updatedAtMs - a.updatedAtMs)
    .slice(0, CONTEXT_CHATS)
  for (const record of recent) {
    const prior = await decodeConversationRecord(session.uid, record, key)
    if (prior.personaId || prior.id === chat.id || prior.userId !== chat.userId || prior.localModelID !== undefined) continue
    checkOwner(chat, key)
    const turns = (await listMessages(session, prior.id)).slice(-8)
    const latest = [...turns].reverse().find((turn) => turn.role === 'user' && turn.text.trim())
    if (!latest) continue
    if (latest.createdAt.getTime() >= cutoff && threads.length < 8) {
      threads.push(prior.kind + ': ' + latest.text.slice(0, 240))
    }
    entries.push({
      id: 'chat:' + prior.id,
      type: prior.kind,
      title: prior.title,
      createdAt: prior.createdAt,
      content: transcript(turns),
    })
  }
  const queryText =
    message === undefined
      ? (focal ?? latestEntries.map((item) => item.content).join('\n')).slice(-2000)
      : [...history.filter((turn) => turn.role === 'assistant').slice(-2).map((turn) => turn.text), message]
          .join(' ')
          .slice(-2000)
  const queryTerms = tokenize(queryText)
  const memories = facts.map((fact) => {
    const importance = fact.importance
    if (typeof importance !== 'number' || (message === undefined && importance < 7)) return null
    if (!fact.statement) return null
    const matches =
      message === undefined
        ? 0
        : [...tokenize(fact.subject + ' ' + fact.statement)].filter((term) => queryTerms.has(term)).length
    return { importance, statement: fact.statement, matches }
  })
  checkOwner(chat, key)
  // The conversation must still exist and still be a hosted one before anything is sent.
  await session.reader.sync().catch(() => [])
  const route = await getChat(session, chat.id)
  checkOwner(chat, key)
  if (!route || route.userId !== chat.userId || route.localModelID !== undefined) {
    throw new Error('Conversation unavailable')
  }
  const journalContext = await retrievePassages(session, deps, chat, key, queryText, entries)
  checkOwner(chat, key)
  return {
    now: now.toString(),
    name,
    bio,
    profile,
    todayContext: formatConversationRecords(latestEntries, 'full'),
    journalContext,
    recentThreads: threads.join('\n'),
    memoryContext: memories
      .filter((memory): memory is NonNullable<typeof memory> => memory !== null)
      .sort((a, b) => b.matches - a.matches || b.importance - a.importance)
      .slice(0, 3)
      .map((memory) => memory.statement.slice(0, 240))
      .join('\n'),
    focalEntry: focal,
  }
}

/** Fail closed when a required turn cannot be restored from the vault. */
export async function readHistory(session: VaultSession, chat: Chat, key: CryptoKey | null): Promise<ChatMessage[]> {
  const checkOwner: ReturnType<typeof ownerCheck> = ownerCheck(session)
  checkOwner(chat, key)
  // Ask the catalog what changed first: history must not come from a stale cache.
  await session.reader.sync()
  const messages = await listMessages(session, chat.id, true)
  checkOwner(chat, key)
  return messages
}
