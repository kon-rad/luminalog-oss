// Keeps the server's chunk index in step with entries written in this browser.
// After a save the unlocked client cuts the plaintext into chunks and sends
// them over TLS to PUT /v1/rag/index (through the same-origin proxy), the same
// request the iOS app makes. After a delete it purges the entry's chunks.
//
// Indexing is a side effect of a save, never part of it: every function here
// resolves without throwing, makes one attempt and never retries. A refusal
// (403 without AI data sharing consent, 402 without the plan) is final for
// that save. Nothing here states or changes consent.

import { auth } from '@/lib/firebase'
import { apiDelete, apiErrorStatus, apiPut, isAllowanceError, isProRequired } from '@/lib/api/client'
import { BACKGROUND } from '@/lib/credits/headers'
import { canChunkLikeIOS, passages } from '@/lib/ai/passages'

/** Body of PUT /v1/rag/index. The owner is the token's uid, never a field. */
export type ChunkIndexBody = {
  entryId: string
  type: string
  /** Days since the Unix epoch (UTC) of the entry's creation. */
  dayIndex: number
  wordCount: number
  chunks: string[]
}

/** Days since the Unix epoch (UTC), as iOS `ServerSemanticIndex.dayIndex`. */
export function dayIndexFor(date: Date): number {
  return Math.floor(date.getTime() / 86_400_000)
}

/** Word count as iOS sends it: split on space, tab and newline, dropping empty
 * pieces. A CRLF pair is one character in Swift and does not split. */
export function indexWordCount(text: string): number {
  return text.split(/[ \t]|(?<!\r)\n/).filter(Boolean).length
}

export function chunkIndexBody(entryId: string, content: string, createdAt: Date): ChunkIndexBody {
  return {
    entryId,
    // iOS indexes every journal entry's text under "text".
    type: 'text',
    dayIndex: dayIndexFor(createdAt),
    wordCount: indexWordCount(content),
    chunks: passages(content),
  }
}

export type IndexOutcome = 'indexed' | 'removed' | 'refused' | 'failed' | 'skipped'

function outcomeOf(err: unknown): IndexOutcome {
  return apiErrorStatus(err) === 403 || isProRequired(err) || isAllowanceError(err) ? 'refused' : 'failed'
}

/**
 * Replace the indexed chunks of one entry. `createdAt` may be a promise so a
 * caller that has to look the date up does not delay its save. `account`, when
 * given, is the uid the entry belongs to: the call is skipped unless that user
 * is still signed in. Never throws.
 */
export async function indexEntryChunks(
  entryId: string,
  content: string,
  createdAt: Date | Promise<Date | undefined>,
  account?: string,
  fileRevision?: number,
): Promise<IndexOutcome> {
  const uid = auth.currentUser?.uid
  // A caller bound to one account (a vault session) never indexes for another.
  if (account !== undefined && uid !== account) return 'skipped'
  // A browser that cannot count graphemes like iOS would store chunks that no
  // client can line up again, so it does not index.
  if (!uid || !entryId || entryId.includes('/') || !canChunkLikeIOS()) return 'skipped'
  try {
    const created = (await createdAt) ?? new Date()
    // The lookup is asynchronous: never index for an account that has changed.
    if (auth.currentUser?.uid !== uid) return 'skipped'
    const body = chunkIndexBody(entryId, content, created)
    await apiPut('/api/rag/index', fileRevision === undefined ? body : { ...body, fileRevision }, BACKGROUND)
    return 'indexed'
  } catch (err) {
    return outcomeOf(err)
  }
}

/** Purge the indexed chunks of a deleted entry. `account` as in `indexEntryChunks`. Never throws. */
export async function removeEntryChunks(entryId: string, account?: string): Promise<IndexOutcome> {
  if (!auth.currentUser || !entryId || entryId.includes('/')) return 'skipped'
  if (account !== undefined && auth.currentUser.uid !== account) return 'skipped'
  try {
    await apiDelete(`/api/rag/${encodeURIComponent(entryId)}`)
    return 'removed'
  } catch (err) {
    return outcomeOf(err)
  }
}
