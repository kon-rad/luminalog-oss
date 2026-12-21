import { Collection } from 'chromadb'
import { getJournalsCollection, resetJournalsCollection } from '../db/chroma'
import { embed } from './aiClient'

/** True for errors indicating our cached collection handle is stale — e.g. the
 *  collection was deleted + recreated (a new UUID) out from under us, so Chroma
 *  reports NotFound for the old handle. */
function isCollectionNotFound(err: unknown): boolean {
  const name = (err as { name?: string })?.name ?? ''
  const msg = (err as { message?: string })?.message ?? ''
  return /NotFound|could not be found|does not exist/i.test(`${name} ${msg}`)
}

/**
 * Run a Chroma op against the journals collection. If the cached collection handle
 * is stale (NotFound — the collection was wiped/recreated), drop the cache and retry
 * ONCE with a fresh handle. This makes index/search self-heal after a collection
 * wipe (e.g. the 512→1024-dim migration) without a server restart.
 */
async function withJournalsCollection<T>(op: (col: Collection) => Promise<T>): Promise<T> {
  try {
    return await op(await getJournalsCollection())
  } catch (err) {
    if (!isCollectionNotFound(err)) throw err
    resetJournalsCollection()
    return await op(await getJournalsCollection())
  }
}

// Bump when the CLIENT chunker algorithm changes so stale-chunked entries can be
// re-indexed. Stored on every row's metadata.
export const CHUNKER_VERSION = 1

export interface IndexChunksParams {
  fileRevision?: number
  fileOnly?: boolean
  userId: string
  entryId: string
  type: string
  dayIndex: number
  wordCount: number
  chunks: string[]
}

export interface ChunkHit {
  entryId: string
  chunkIndex: number
  score: number
  /** Present only when the stored chunk metadata carries one. Never synthesised. */
  revision?: string | number
}

/** Conversation transcripts are indexed under `chat:<threadId>`; everything else is a journal entry. */
export const CHAT_ENTRY_PREFIX = 'chat:'

export type ChunkKind = 'journal' | 'conversation'
export type SearchScope = 'journal' | 'conversation' | 'threads'

export interface SearchOptions {
  /** Resolved from Postgres, never passed directly from the request. */
  fileKeys?: string[]
  /** Omitted: every chunk the caller owns (the behaviour released clients rely on). */
  scope?: SearchScope
  /** Conversation scope only: drop this thread's own transcript chunks. */
  excludeThreadId?: string
}

export function kindForEntry(entryId: string): ChunkKind {
  return entryId.startsWith(CHAT_ENTRY_PREFIX) ? 'conversation' : 'journal'
}

// Rows indexed before `kind` existed have no such key, and Chroma cannot prefix-match
// a metadata string, so a where clause cannot tell an old conversation row from an old
// journal row. Journal scope over-fetches by this factor and drops `chat:` rows after
// the query, which keeps old conversation rows out of the results. They can still use
// up result slots until those threads are indexed again.
const JOURNAL_OVERFETCH = 2

function chunkId(userId: string, entryId: string, i: number): string {
  return `${userId}__${entryId}__${i}`
}

/**
 * The UTC day an entry's chunks are stored under (all of an entry's chunks share
 * one day), read so a delete can recompute the constellation star after purging.
 * Null if the entry has no indexed chunks. userId-scoped.
 */
export async function getEntryDay(userId: string, entryId: string): Promise<number | null> {
  const res = await withJournalsCollection(col =>
    col.get({
      where: { $and: [{ userId: { $eq: userId } }, { entryId: { $eq: entryId } }] },
      include: ['metadatas'] as any,
      limit: 1,
    }),
  )
  const meta = (res.metadatas?.[0] ?? null) as { dayIndex?: number } | null
  return typeof meta?.dayIndex === 'number' ? meta.dayIndex : null
}

/** Delete all of an entry's chunk rows (idempotent, userId-scoped). */
export async function deleteEntryChunks(userId: string, entryId: string): Promise<void> {
  await withJournalsCollection(col =>
    col.delete({
      where: { $and: [{ userId: { $eq: userId } }, { entryId: { $eq: entryId } }] },
    }),
  )
}

/**
 * Re-index an entry: purge its old chunks, embed the new chunks via the active
 * provider (Venice BGE-M3 as of ADR-0139, matching the index's vector space),
 * and add one row per chunk.
 * Rows carry NO text — only the vector + metadata. Deterministic ids make it a
 * clean replace. Returns the number of chunks indexed.
 */
export async function indexEntryChunks(p: IndexChunksParams): Promise<number> {
  if (p.chunks.length === 0) {
    await deleteEntryChunks(p.userId, p.entryId)
    return 0
  }
  // Embed ONCE (expensive) outside the collection retry.
  const embeddings = await embed(p.chunks)
  const ids = p.chunks.map((_, i) => chunkId(p.userId, p.entryId, i))
  const metadatas = p.chunks.map((_, i) => ({
    userId: p.userId,
    entryId: p.entryId,
    chunkIndex: i,
    chunkerVersion: CHUNKER_VERSION,
    ...(p.fileRevision !== undefined && {
      revision: p.fileRevision, fileKey: p.entryId + ':' + p.fileRevision,
    }),
    kind: p.fileOnly ? 'file' : kindForEntry(p.entryId),
    type: p.type,
    dayIndex: p.dayIndex,
    wordCount: p.wordCount,
  }))
  // Purge old chunks + add new ones as one unit, so a stale-collection reset
  // retries both together (a clean replace).
  await withJournalsCollection(async col => {
    await col.delete({
      where: { $and: [{ userId: { $eq: p.userId } }, { entryId: { $eq: p.entryId } }] },
    })
    await col.add({ ids, embeddings, metadatas })
  })
  return p.chunks.length
}

/**
 * The Chroma filter for a search. The owner always comes first and always from the
 * caller's argument. Scope and thread exclusion are part of the same clause, so they
 * apply before ranking instead of trimming an already truncated list.
 */
export function searchWhere(userId: string, options: SearchOptions = {}): Record<string, unknown> {
  const owner = { userId: { $eq: userId } }
  const clauses: Record<string, unknown>[] = [owner]
  // Generic documents are opt-in. Legacy journal and chat requests must
  // never pull them into a prompt. $ne includes rows predating kind.
  if (!options.fileKeys || options.scope === 'journal') clauses.push({ kind: { $ne: 'file' } })
  if (options.scope === 'journal') clauses.push({ kind: { $ne: 'conversation' } })
  if (options.scope === 'threads') clauses.push({ kind: { $eq: 'conversation' } })
  if ((options.scope === 'conversation' || options.scope === 'threads') && options.excludeThreadId) {
    clauses.push({ entryId: { $ne: CHAT_ENTRY_PREFIX + options.excludeThreadId } })
  }
  if (options.fileKeys) clauses.push({ fileKey: { $in: options.fileKeys } })
  return clauses.length === 1 ? owner : { $and: clauses }
}

/**
 * Embed the query, cosine ANN over the caller's chunks only, and return chunk
 * references (never text). Cosine distance is mapped to a [0,1] similarity score.
 * Throws when the embedding provider or Chroma fails, so callers can tell a failed
 * search from one that completed with no matches.
 */
export async function searchChunks(
  userId: string,
  queryText: string,
  topK: number,
  options: SearchOptions = {},
): Promise<ChunkHit[]> {
  if (options.fileKeys?.length === 0) return []
  const journalOnly = options.scope === 'journal'
  const [queryEmbedding] = await embed([queryText])
  const res = await withJournalsCollection(col =>
    col.query({
      queryEmbeddings: [queryEmbedding],
      nResults: journalOnly ? topK * JOURNAL_OVERFETCH : topK,
      where: searchWhere(userId, options) as any,
      include: ['metadatas', 'distances'] as any,
    }),
  )
  const metas = (res.metadatas?.[0] ?? []) as Array<{
    entryId?: string; chunkIndex?: number; revision?: unknown
  }>
  const dists = (res.distances?.[0] ?? []) as number[]
  return metas
    .map((m, i) => {
      const hit: ChunkHit = {
        entryId: String(m?.entryId ?? ''),
        chunkIndex: Number(m?.chunkIndex ?? 0),
        score: 1 - (dists[i] ?? 1),
      }
      const revision = m?.revision
      if ((typeof revision === 'string' && revision.length > 0) ||
          (typeof revision === 'number' && Number.isFinite(revision))) {
        hit.revision = revision
      }
      return hit
    })
    .filter(h => h.entryId)
    .filter(h => !journalOnly || kindForEntry(h.entryId) === 'journal')
    .filter(h => options.scope !== 'threads' || kindForEntry(h.entryId) === 'conversation')
    .slice(0, topK)
}
