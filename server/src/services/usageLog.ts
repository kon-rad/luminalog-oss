import { AsyncLocalStorage } from 'node:async_hooks'

/**
 * Per-request accounting context. `uid` and `route` are set by `firebaseAuth`,
 * with the origin and operation id the client sent. The credits gate adds who
 * pays and whether the call draws from the caller's allowance.
 */
export interface UsageContext {
  hold?: string
  writes?: Promise<void>[]
  uid: string
  route: string
  origin?: 'user' | 'background'
  operationId?: string | null
  feature?: string
  /** Non-PII companion catalog id when a request belongs to a companion conversation. */
  personaId?: string | null
  payer?: 'argo' | 'user_key'
  tier?: 'free' | 'pro' | 'pro_plus'
  /** True once the gate admitted a subscriber's call that Argo pays for. */
  charge?: boolean
  /** True when an older app build was let through under the legacy daily cap. */
  legacy?: boolean
}

export const usageContext = new AsyncLocalStorage<UsageContext>()

/** Accounting data for one provider call. Never a prompt, a reply or journal text. */
export interface UsageRecord {
  context: UsageContext
  atMs: number
  provider: string
  model: string | null
  cachedTokens?: number | null
  inputTokens: number | null
  outputTokens: number | null
  reportedCostUsd: number | null
  characters: number | null
  audioSeconds: number | null
  imageCount?: number | null
  inputImageCount?: number | null
  musicTracks?: number | null
  musicSeconds?: number | null
  videoSeconds?: number | null
  failed: boolean
}

type UsageRecorder = (record: UsageRecord) => void
let recorder: UsageRecorder | null = null

/** Where durable usage records go. Unset (as in most tests), only the log line is written. */
export function setUsageRecorder(next: UsageRecorder | null): void {
  recorder = next
}

const OPERATION_ID = /^[A-Za-z0-9._-]{1,64}$/

/** The origin and operation id a client tagged the request with. */
export function usageFieldsFromHeaders(
  headers: Record<string, unknown> | undefined,
): { origin: 'user' | 'background'; operationId: string | null } {
  const origin = headers?.['x-argo-ai-origin']
  const operationId = headers?.['x-argo-operation-id']
  return {
    origin: typeof origin === 'string' && origin.trim().toLowerCase() === 'background' ? 'background' : 'user',
    operationId: typeof operationId === 'string' && OPERATION_ID.test(operationId.trim()) ? operationId.trim() : null,
  }
}

const count = (v: unknown) => typeof v === 'number' && Number.isFinite(v) && v >= 0 ? v : null

/**
 * Hand one provider call to the durable recorder. It must never throw into, or
 * be awaited by, the request that made the call.
 */
export function emitUsage(fields: {
  provider: string
  model: string | null
  cachedTokens?: number | null
  inputTokens?: number | null
  outputTokens?: number | null
  reportedCostUsd?: number | null
  characters?: number | null
  audioSeconds?: number | null
  imageCount?: number | null
  inputImageCount?: number | null
  musicTracks?: number | null
  musicSeconds?: number | null
  videoSeconds?: number | null
  failed?: boolean
}): void {
  const context = usageContext.getStore()
  if (!context || !recorder) return
  try {
    recorder({
      context: { ...context }, atMs: Date.now(), provider: fields.provider, model: fields.model,
      cachedTokens: count(fields.cachedTokens), inputTokens: count(fields.inputTokens), outputTokens: count(fields.outputTokens),
      reportedCostUsd: count(fields.reportedCostUsd), characters: count(fields.characters),
      audioSeconds: count(fields.audioSeconds),
      imageCount: count(fields.imageCount),
      inputImageCount: count(fields.inputImageCount),
      musicTracks: count(fields.musicTracks),
      musicSeconds: count(fields.musicSeconds),
      videoSeconds: count(fields.videoSeconds),
      failed: fields.failed === true,
    })
  } catch (error) {
    console.error('[usage] recorder failed', error instanceof Error ? error.message : 'error')
  }
}

/** Only provider accounting data is recorded. No prompts or output text. */
export function logUsage(provider: string, requestedModel: string, payload: unknown): void {
  const context = usageContext.getStore()
  if (!context) return
  const data = payload && typeof payload === 'object' ? payload as Record<string, any> : {}
  const usage = data.usage && typeof data.usage === 'object' ? data.usage : {}
  const cost = data.cost && typeof data.cost === 'object' ? data.cost : {}
  const number = (v: unknown) => typeof v === 'number' && Number.isFinite(v) && v >= 0 ? v : null
  console.log(JSON.stringify({ event: 'ai_usage', uid: context.uid, route: context.route,
    timestamp: new Date().toISOString(), provider, requestedModel,
    model: typeof data.model === 'string' ? data.model : null,
    inputTokens: number(usage.prompt_tokens), outputTokens: number(usage.completion_tokens),
    totalTokens: number(usage.total_tokens), costUsd: number(cost.usd), costDiem: number(cost.diem) }))
  // A null payload is a failed call, or a stream that ended without usage data:
  // recorded, and never charged.
  emitUsage({
    provider, model: typeof data.model === 'string' ? data.model : requestedModel,
    cachedTokens: usage.prompt_tokens_details?.cached_tokens,
    inputTokens: usage.prompt_tokens ?? usage.input_tokens, outputTokens: usage.completion_tokens ?? usage.output_tokens,
    reportedCostUsd: cost.usd, audioSeconds: data.duration,
    failed: payload === null || payload === undefined,
  })
}

/** Observe the existing response as consumed; do not clone or drain a stream. */
export function observeUsage(response: Response, provider: string, model: string, stream: boolean): Response {
  const context = usageContext.getStore()
  if (!context) return response
  const record = (payload: unknown) => usageContext.run(context, () => logUsage(provider, model, payload))
  if (!response.ok) { record(null); return response }
  if (!stream) {
    const json = response.json.bind(response)
    Object.defineProperty(response, 'json', { configurable: true, value: async () => {
      try {
        const value = await json()
        record(value)
        return value
      } catch (error) {
        record(null)
        throw error
      }
    } })
    return response
  }
  if (!response.body) return response
  const decoder = new TextDecoder()
  let pending = ''
  let logged = false
  let lastUsage: Record<string,unknown> | undefined
  const flush = () => {
    if (!logged) record(lastUsage ?? null)
    logged = true
  }
  const observeLine = (line: string) => {
    if (!line.startsWith('data:')) return
    if (line.slice(5).trim()==='[DONE]') { flush(); return }
    try {
      const value = JSON.parse(line.slice(5).trim())
      if (value.usage || value.cost) {
        lastUsage = { model:value.model ?? lastUsage?.model, usage:value.usage ?? lastUsage?.usage, cost:value.cost ?? lastUsage?.cost }
        if (value.cost?.usd != null) flush()
      }
    } catch { /* partial or terminal event */ }
  }
  const reader = response.body.getReader()
  const body = new ReadableStream<Uint8Array>({
    async pull(controller) {
      try {
        const result = await reader.read()
        if (result.done) {
          observeLine(pending + decoder.decode())
          flush()
          controller.close()
          return
        }
        pending += decoder.decode(result.value, { stream: true })
        const lines = pending.split('\n')
        pending = lines.pop() ?? ''
        for (const line of lines) observeLine(line)
        if (pending.length > 65536) pending = ''
        controller.enqueue(result.value)
      } catch (error) {
        flush()
        controller.error(error)
      }
    },
    async cancel(reason) {
      flush()
      await reader.cancel(reason)
    },
  })
  return new Response(body, { status: response.status, statusText: response.statusText, headers: response.headers })
}
