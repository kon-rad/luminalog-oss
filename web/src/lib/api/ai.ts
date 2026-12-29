import { apiGet, apiPost } from '@/lib/api/client'
import type { RequestTags } from '@/lib/credits/headers'
import { JournalType } from '@/lib/firestore/models'

// Typed browser client for the M3 AI/RAG same-origin proxy routes (design §2/§3
// M3-T1). All calls go through `apiPost`, which owns auth + 401-retry + throwing
// on non-2xx, these wrappers just shape the request/response.

export type SummaryResponse = {
  text: string
  model?: string
  generatedAt?: string
}

export type DailyPrompt = {
  area: string
  text: string
}

export type DailyPromptResponse = {
  prompts: DailyPrompt[]
  text: string
  sourceEntryIds: string[]
}

export type SearchResult = {
  journalId: string
  title: string
  type: JournalType
  date: string
  snippet: string
  score: number
}

export type RelatedEntry = SearchResult

/** Pass `BACKGROUND` tags when no user action asked for the summary. */
export function fetchSummary(journalId: string, tags?: RequestTags): Promise<SummaryResponse> {
  return apiPost('/api/ai/summary', { journalId }, undefined, tags)
}

/** Pass `BACKGROUND` tags when no user action asked for the prompts. */
export function fetchDailyPrompt(tags?: RequestTags): Promise<DailyPromptResponse> {
  return apiPost('/api/ai/daily-prompt', {}, undefined, tags)
}

export function fetchRelated(journalId: string, limit?: number): Promise<{ related: RelatedEntry[] }> {
  return apiPost('/api/rag/related', { journalId, ...(limit != null ? { limit } : {}) })
}

/** One ranked chunk reference. The server never returns text: the unlocked
 * client resolves `entryId` and rebuilds the passage at `chunkIndex`. */
export type ChunkHit = {
  entryId: string
  chunkIndex: number
  score: number
  /** Present for newly indexed data; older index rows have none. */
  revision?: number | string
}

export type ChunkSearchRequest = {
  fileFilter?: {
    itemId?: string
    itemType?: string
    entryType?: string
    linksTo?: string
    linkedFrom?: string
    updatedSinceMs?: number
  }
  queryText: string
  topK: number
  scope?: 'journal' | 'conversation'
  /** Conversation retrieval: the thread being answered is never a source. */
  excludeThreadId?: string
}

export type ChunkSearchResponse = {
  hits: ChunkHit[]
  /** False when the service could not run the search. An API that predates
   * the field omits it, which counts as available. */
  available: boolean
  /** False while the index is still catching up, so matches may be missing. */
  indexComplete: boolean
}

function validHit(hit: unknown): hit is ChunkHit {
  const h = hit as Partial<ChunkHit> | null
  return !!h && typeof h.entryId === 'string' && h.entryId.length > 0 && !h.entryId.includes('/') &&
    Number.isSafeInteger(h.chunkIndex) && (h.chunkIndex as number) >= 0 &&
    typeof h.score === 'number' && Number.isFinite(h.score)
}

/**
 * The single search call: POST /api/rag/search, the proxy for the
 * authenticated /v1/rag/search chunk route. Throws synchronously on an empty
 * or oversize query, and rejects on any transport or HTTP failure, so a caller
 * can always tell "could not search" from "searched and found nothing".
 * Malformed hits are dropped here.
 */
export function searchChunks(request: ChunkSearchRequest, signal?: AbortSignal): Promise<ChunkSearchResponse> {
  const queryText = request.queryText.trim()
  if (!queryText) throw new Error('empty query')
  const body: ChunkSearchRequest = { queryText, topK: request.topK }
  if (request.fileFilter) body.fileFilter = request.fileFilter
  if (request.scope) body.scope = request.scope
  if (request.excludeThreadId) body.excludeThreadId = request.excludeThreadId
  return apiPost<{ hits?: unknown; available?: unknown; indexComplete?: unknown; fileFiltered?: unknown } | null>('/api/rag/search', body, signal)
    .then((res) => {
      if (!res || !Array.isArray(res.hits) || (request.fileFilter && res.fileFiltered !== true)) {
        // Older servers may ignore fileFilter. Never display that broader response.
        return { hits: [], available: false, indexComplete: true }
      }
      return {
        hits: res.hits.filter(validHit),
        available: res.available !== false,
        indexComplete: res.indexComplete !== false,
      }
    })
}

export type AIModelsResponse = { models: { id: string; privacy?: string }[]; provider: string }
export async function fetchAIModels(): Promise<AIModelsResponse> {
  const result = await apiGet<AIModelsResponse>('/api/ai/models')
  if (!result || typeof result.provider !== 'string' || !Array.isArray(result.models) ||
      result.models.some(model => !model || typeof model.id !== 'string')) {
    throw new Error('The provider returned an invalid model list. Enter a model ID manually.')
  }
  return result
}
