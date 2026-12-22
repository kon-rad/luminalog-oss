// Journal search for the single Search field. The server ranks encrypted
// chunk references; this module resolves them in the unlocked browser:
// fetch only the referenced entries, check the owner, rebuild the matched
// passage and return one row per entry. There is no local ranking, no
// substitute result set and no read of the wider library.

import { auth } from '@/lib/firebase'
import { getCachedDEK } from '@/lib/crypto/dek'
import { apiErrorStatus, isProRequired } from '@/lib/api/client'
import { aiRefusal, type AIRefusal } from '@/lib/credits/refusal'
import { searchChunks, type ChunkHit } from '@/lib/api/ai'
import { getEntriesByIds } from '@/lib/firestore/journals'
import { passages } from '@/lib/ai/passages'
import type { JournalEntry } from '@/lib/firestore/models'

export const JOURNAL_SEARCH_TOP_K = 50

export type JournalSearchItem = {
  entry: JournalEntry
  /** The matched passage, decrypted in this browser. */
  snippet: string
  score: number
}

export type JournalSearchOutcome =
  /** The search ran. `items` may be empty; `partial` means the index is still
   * catching up and some matches may be missing. */
  | { status: 'results'; items: JournalSearchItem[]; partial: boolean }
  /** Offline, a network or server failure, or the service said it could not search. */
  | { status: 'unavailable' }
  /** AI data sharing is off for this account. */
  | { status: 'consent' }
  /** The current plan does not include search. */
  | { status: 'plan' }
  /** Monthly AI allowance was exhausted. */
  | { status: 'refused'; refusal: AIRefusal }
  /** The account or key changed while the search ran; the result was discarded. */
  | { status: 'discarded' }

function sameSession(uid: string, key: CryptoKey | null): boolean {
  return !!key && auth.currentUser?.uid === uid && getCachedDEK() === key
}

/**
 * Run one journal search for `uid`. Never throws: every failure maps to an
 * outcome the UI can explain.
 */
export async function searchJournal(query: string, uid: string): Promise<JournalSearchOutcome> {
  const key = getCachedDEK()
  if (!sameSession(uid, key)) return { status: 'discarded' }
  if (typeof navigator !== 'undefined' && navigator.onLine === false) return { status: 'unavailable' }

  let response
  try {
    response = await searchChunks({ queryText: query, topK: JOURNAL_SEARCH_TOP_K, scope: 'journal' })
  } catch (err) {
    if (!sameSession(uid, key)) return { status: 'discarded' }
    if (isProRequired(err)) return { status: 'plan' }
    const refusal = aiRefusal(err)
    if (refusal) return { status: 'refused', refusal }
    if (apiErrorStatus(err) === 403) return { status: 'consent' }
    return { status: 'unavailable' }
  }
  if (!sameSession(uid, key)) return { status: 'discarded' }
  if (!response.available) return { status: 'unavailable' }

  // Group hits per entry, best first. Conversation references ("chat:<id>")
  // are not journal entries and are skipped.
  const byEntry = new Map<string, ChunkHit[]>()
  for (const hit of response.hits.slice(0, JOURNAL_SEARCH_TOP_K)) {
    if (hit.entryId.includes(':')) continue
    const list = byEntry.get(hit.entryId)
    if (list) list.push(hit)
    else byEntry.set(hit.entryId, [hit])
  }

  let entries: Map<string, JournalEntry>
  try {
    entries = await getEntriesByIds(Array.from(byEntry.keys()))
  } catch {
    return sameSession(uid, key) ? { status: 'unavailable' } : { status: 'discarded' }
  }
  if (!sameSession(uid, key)) return { status: 'discarded' }

  const items: JournalSearchItem[] = []
  byEntry.forEach((hits, entryId) => {
    const entry = entries.get(entryId)
    // Unresolvable, deleted or foreign references are skipped.
    if (!entry || entry.userId !== uid) return
    const chunks = passages(entry.content)
    // Best chunk whose index still exists in the current text. An entry whose
    // every hit is stale is skipped.
    const best = [...hits].sort((a, b) => b.score - a.score).find((hit) => chunks[hit.chunkIndex])
    if (!best) return
    items.push({ entry, snippet: chunks[best.chunkIndex], score: best.score })
  })
  // Stable sort keeps the server order for equal scores.
  items.sort((a, b) => b.score - a.score)
  return { status: 'results', items, partial: !response.indexComplete }
}
