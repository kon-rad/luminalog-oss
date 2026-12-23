import { vaultCatalog } from '../services/vault/accountBackend'
import { SqlCatalogStore } from '../services/vault/catalogStore'
import { fileFilter, type FileFilter } from '../services/vault/fileIndex'
import { permitsHostedConversation } from '../services/hostedConversation'
import { Router, Request, Response } from 'express'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { requireAiConsent } from '../middleware/requireAiConsent'
import { creditsGate } from '../middleware/requireCredits'
import {
  indexEntryChunks, deleteEntryChunks, searchChunks, getEntryDay, CHAT_ENTRY_PREFIX, SearchOptions,
} from '../services/ragStore'
import { updateConstellationForDay } from '../services/constellation/constellationService'
import { computeJournalGraph } from '../services/ragGraph'

/**
 * Recompute the user's Soul Constellation for one day, off the request's critical
 * path. Server-side, zero-knowledge: derives the day's centroid from the stored
 * chunk vectors (no text) and re-projects the star field. Non-fatal, a failure is
 * logged and never fails the index/delete that triggered it.
 */
async function refreshConstellationForDay(userId: string, dayIndex: number): Promise<void> {
  try {
    await updateConstellationForDay(userId, dayIndex)
  } catch (e) {
    console.error('[rag] constellation refresh failed', { dayIndex }, e)
  }
}

// Chunk-level semantic RAG. The vector store holds NO journal text, only vectors
// + metadata. Chunking happens on the CLIENT (deterministic); this router just
// embeds (via the active provider) and stores/searches. Ownership is the token uid.
export const ragRouter = Router()
ragRouter.use(firebaseAuth)

const DEFAULT_TOP_K = 8
const MAX_TOP_K = 50
// Conversation retrieval returns a handful of passages for a prompt, not a result list.
const MAX_CONVERSATION_TOP_K = 5
const MAX_THREAD_ID_LENGTH = 200

// Restrict semantic search to current, published files. Refuse oversized
// selections rather than silently dropping candidates before ranking.
async function indexedFiles(uid: string, filter: FileFilter) {
  const store = await vaultCatalog()
  if (!(store instanceof SqlCatalogStore)) throw new Error('Catalog unavailable')
  const rows = await store.findFiles(uid, filter, 1001)
  if (rows.length > 1000) return null
  return rows.flatMap(row => {
    if (row.localModel || row.itemId.startsWith(CHAT_ENTRY_PREFIX)) return []
    if (!['file', 'entry', 'conversation'].includes(row.itemType)) return []
    const entryId = row.itemType === 'conversation' ? CHAT_ENTRY_PREFIX + row.itemId : row.itemId
    return [{ entryId, revision: row.revision, fileOnly: row.itemType === 'file' }]
  })
}

// PUT /v1/rag/index: re-index one entry's client-supplied chunks.
export async function indexHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const body = req.body as {
    entryId?: unknown; fileRevision?: unknown; type?: unknown; dayIndex?: unknown; wordCount?: unknown; chunks?: unknown
  }
  if (typeof body.entryId !== 'string' || body.entryId.length === 0) {
    res.status(400).json({ error: 'Missing entryId' }); return
  }
  if (!Array.isArray(body.chunks) || body.chunks.some(c => typeof c !== 'string')) {
    res.status(400).json({ error: 'chunks must be a string array' }); return
  }
  const dayIndex = typeof body.dayIndex === 'number' ? body.dayIndex : 0
  try {
    if (body.entryId.startsWith('chat:') && !(await permitsHostedConversation(uid, body.entryId.slice(5)))) {
      res.status(403).json({ error: 'Hosted AI is unavailable for this conversation' })
      return
    }
    let fileOnly = false
    const revision = body.fileRevision
    if (revision !== undefined) {
      const itemId = body.entryId.replace(/^chat:/, '')
      if (typeof revision !== 'number' || !Number.isSafeInteger(revision) || revision < 1 ||
          !fileFilter.safeParse({ itemId }).success) {
        res.status(400).json({ error: 'invalid_file_revision' }); return
      }
      const [file] = await indexedFiles(uid, { itemId }) ?? []
      fileOnly = file?.fileOnly ?? false
      if (file?.entryId !== body.entryId || file.revision !== revision) {
        res.status(409).json({ error: 'item_conflict' }); return
      }
    }
    const n = await indexEntryChunks({
      ...(typeof revision === 'number' && { fileRevision: revision, fileOnly }),
      userId: uid, // ownership from the token, NEVER the body
      entryId: body.entryId,
      type: typeof body.type === 'string' ? body.type : 'text',
      dayIndex,
      wordCount: typeof body.wordCount === 'number' ? body.wordCount : 0,
      chunks: body.chunks as string[],
    })
    // Keep the day's constellation star in sync with the just-indexed chunks.
    if (!fileOnly) await refreshConstellationForDay(uid, dayIndex)
    res.json({ ok: true, entryId: body.entryId, chunks: n })
  } catch (e) {
    console.error('[rag/index]', { error: (e as Error)?.name })
    res.status(500).json({ error: 'Index failed' })
  }
}

// DELETE /v1/rag/:entryId: purge an entry's chunks.
export async function deleteHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const entryId = String(req.params.entryId)
  if (!entryId) { res.status(400).json({ error: 'Missing entryId' }); return }
  try {
    // Capture the entry's day BEFORE purging its chunks so we can recompute it
    // (the star may lose its ≥750-word qualification once the entry is gone).
    const dayIndex = await getEntryDay(uid, entryId)
    await deleteEntryChunks(uid, entryId)
    if (dayIndex !== null) {
      await refreshConstellationForDay(uid, dayIndex)
    }
    res.json({ deleted: true, entryId })
  } catch (e) {
    console.error('[rag/delete]', e)
    res.status(500).json({ error: 'Delete failed' })
  }
}

// POST /v1/rag/search: return chunk references (entryId + chunkIndex + score).
//
// Request: { queryText, topK?, scope?: 'journal' | 'conversation' | 'threads', excludeThreadId? }
//   no scope       every chunk the caller owns, topK default 8, max 50 (released clients)
//   'journal'      journal entries only, topK default 8, max 50
//   'conversation' journal entries and prior conversations, topK default 5, max 5,
//                  minus the thread named by excludeThreadId
// Response: always 200 with { hits, available }. `available: false` means retrieval
// did not complete (embedding provider or vector store failed) and hits is empty;
// `available: true` with no hits means the search ran and matched nothing.
export async function searchHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const body = req.body as {
    queryText?: unknown; fileFilter?: unknown; topK?: unknown; scope?: unknown; excludeThreadId?: unknown
  }
  if (typeof body.queryText !== 'string' || body.queryText.trim().length === 0) {
    res.status(400).json({ error: 'Missing queryText' }); return
  }
  if (body.scope !== undefined && body.scope !== 'journal' && body.scope !== 'conversation' && body.scope !== 'threads') {
    res.status(400).json({ error: 'Invalid scope' }); return
  }
  const options: SearchOptions = {}
  if (body.scope !== undefined) options.scope = body.scope
  if (body.excludeThreadId !== undefined) {
    const raw = typeof body.excludeThreadId === 'string' ? body.excludeThreadId : ''
    const threadId = raw.startsWith(CHAT_ENTRY_PREFIX) ? raw.slice(CHAT_ENTRY_PREFIX.length) : raw
    if (!threadId || threadId.length > MAX_THREAD_ID_LENGTH || threadId.includes('/')) {
      res.status(400).json({ error: 'Invalid excludeThreadId' }); return
    }
    if (options.scope === 'conversation' || options.scope === 'threads') options.excludeThreadId = threadId
  }
  const conversation = options.scope === 'conversation' || options.scope === 'threads'
  const maxTopK = conversation ? MAX_CONVERSATION_TOP_K : MAX_TOP_K
  const requested = typeof body.topK === 'number' && Number.isFinite(body.topK)
    ? Math.floor(body.topK)
    : Math.min(DEFAULT_TOP_K, maxTopK)
  const topK = Math.min(maxTopK, Math.max(1, requested))
  try {
    if (body.fileFilter !== undefined) {
      const parsed = fileFilter.safeParse(body.fileFilter)
      if (!parsed.success) { res.status(400).json({ error: 'invalid_filter' }); return }
      const files = await indexedFiles(uid, parsed.data)
      if (!files) { res.status(400).json({ error: 'narrow_file_filter' }); return }
      if (!files.length) { res.json({ hits: [], available: true, fileFiltered: true }); return }
      options.fileKeys = files.map(f => f.entryId + ':' + f.revision)
    }
    // Ownership from the token, NEVER the body.
    const hits = await searchChunks(uid, body.queryText, topK, options)
    res.json({ hits, available: true, ...(options.fileKeys && { fileFiltered: true }) })
  } catch (e) {
    // Log the error class only: provider and store errors can echo the request,
    // and the request is the user's query.
    console.error('[rag/search] retrieval unavailable', { error: (e as { name?: string })?.name ?? 'Error' })
    // Fail-soft: still 200 with no hits so chat/AI continues without context, but
    // flagged so clients can show "unavailable" instead of "no matches".
    res.json({ hits: [], available: false })
  }
}

// POST /v1/rag/graph: journal similarity graph (entry ids + edges, no text).
export async function graphHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    const graph = await computeJournalGraph(uid)
    res.json(graph)
  } catch (e) {
    console.error('[rag/graph]', e)
    // Fail-soft: an empty graph renders as "not enough entries yet".
    res.json({ nodes: [], edges: [] })
  }
}

// Embeddings always run on Argo's key. Deleting an entry's chunks stays ungated.
ragRouter.put('/index', creditsGate({ feature: 'rag_index', ownKey: false }), requireAiConsent, indexHandler)
ragRouter.post('/search', creditsGate({ feature: 'rag_search', ownKey: false }), requireAiConsent, searchHandler)
// The graph is computed from stored vectors, with no provider call: subscription only.
ragRouter.post('/graph', creditsGate({ feature: 'rag_graph', ownKey: false, check: 'subscription' }), requireAiConsent, graphHandler)
ragRouter.delete('/:entryId', deleteHandler)
