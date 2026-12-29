import { config } from '../config'
import { Readable } from 'stream'
import { aiSelection, hasAiSelection, AiSelectionError } from './aiSelection'
import { customAiFetch } from './customAiTransport'
import { logUsage, observeUsage } from './usageLog'

// Together's REST base, used by `transcribeAudioTogether()` and the Together chat
// path. STT falls back here whenever the active provider is not Venice, since
// Morpheus has no speech-to-text endpoint of its own (ADR-0085, ADR-0138).
const TOGETHER_BASE = 'https://api.together.xyz/v1'

// Defaults mirror the Zod defaults in config.ts, but are duplicated here so the
// provider resolver is robust even when a test mocks `config` with a partial object.
const DEFAULT_TOGETHER_CHAT_MODEL = 'meta-llama/Llama-3.3-70B-Instruct-Turbo'
const DEFAULT_TOGETHER_EMBEDDING_MODEL = 'intfloat/multilingual-e5-large-instruct'
const DEFAULT_MORPHEUS_BASE = 'https://api.mor.org/api/v1'
const DEFAULT_MORPHEUS_CHAT_MODEL = 'llama-3.3-70b'
const DEFAULT_MORPHEUS_EMBEDDING_MODEL = 'text-embedding-bge-m3'
const DEFAULT_VENICE_BASE = 'https://api.venice.ai/api/v1'
const DEFAULT_VENICE_CHAT_MODEL = 'deepseek-v4-1-flash-uncensored'
const DEFAULT_VENICE_STT_MODEL = 'openai/whisper-large-v3'
const DEFAULT_VENICE_EMBEDDING_MODEL = 'text-embedding-bge-m3'

// Per-provider defaults for the LIVE VOICE turn, which is latency-critical and
// picks its provider independently of AI_PROVIDER (ADR-0109). Together and Morpheus
// defaults are measured fast, currently-routable ids. Venice's default is unmeasured:
// it was chosen as a deliberate product decision (ADR-0138) to accept latency risk;
// see the VOICE_AI_PROVIDER note in config.ts.
// The Morpheus one is deliberately `deepseek-v4-flash` (a routable slug that
// returns real `content`), NOT `deepseek-v4-pro` (a reasoning model whose output
// lands in `reasoning_content`, so it would stream an empty reply to the call).
const DEFAULT_VOICE_TOGETHER_MODEL = 'meta-llama/Llama-3.3-70B-Instruct-Turbo'
const DEFAULT_VOICE_MORPHEUS_MODEL = 'deepseek-v4-flash'
const DEFAULT_VOICE_VENICE_MODEL = DEFAULT_VENICE_CHAT_MODEL

export type AiProviderName = 'together' | 'morpheus' | 'venice' | 'openai' | 'custom'
export interface AiProvider {
  name: AiProviderName
  baseUrl: string
  apiKey: string
  chatModel: string
  embeddingModel: string
}

function togetherProvider(): AiProvider {
  return {
    name: 'together',
    baseUrl: TOGETHER_BASE,
    apiKey: config.TOGETHER_AI_API_KEY ?? '',
    chatModel: config.TOGETHER_CHAT_MODEL ?? DEFAULT_TOGETHER_CHAT_MODEL,
    embeddingModel: config.TOGETHER_EMBEDDING_MODEL ?? DEFAULT_TOGETHER_EMBEDDING_MODEL,
  }
}

function morpheusProvider(): AiProvider {
  return {
    name: 'morpheus',
    baseUrl: config.MORPHEUS_BASE_URL ?? DEFAULT_MORPHEUS_BASE,
    apiKey: config.MORPHEUS_API_KEY ?? '',
    chatModel: config.MORPHEUS_CHAT_MODEL ?? DEFAULT_MORPHEUS_CHAT_MODEL,
    embeddingModel: config.MORPHEUS_EMBEDDING_MODEL ?? DEFAULT_MORPHEUS_EMBEDDING_MODEL,
  }
}

function veniceModel(model: string): string {
  return ['gemini-4-neon', 'gemini-3-5-flash-lite'].includes(model) ? 'gemini-3-5-flash' : model
}

function veniceProvider(): AiProvider {
  return {
    name: 'venice',
    baseUrl: config.VENICE_BASE_URL ?? DEFAULT_VENICE_BASE,
    apiKey: config.VENICE_AI_API_KEY ?? '',
    chatModel: veniceModel(config.VENICE_CHAT_MODEL ?? DEFAULT_VENICE_CHAT_MODEL),
    embeddingModel: config.VENICE_EMBEDDING_MODEL ?? DEFAULT_VENICE_EMBEDDING_MODEL,
  }
}

/**
 * The single active provider selected by AI_PROVIDER. There is NO cross-provider
 * fallback — a failed call is retried against the SAME provider (`fetchWithRetry`)
 * and then surfaced. Returns a `{ primary }` shape so existing callers keep working.
 */
export function resolveDefaultProviders(): { primary: AiProvider } {
  const name: AiProviderName =
    config.AI_PROVIDER === 'morpheus' ? 'morpheus' :
    config.AI_PROVIDER === 'venice' ? 'venice' : 'together'
  const primary =
    name === 'morpheus' ? morpheusProvider() :
    name === 'venice' ? veniceProvider() : togetherProvider()
  return { primary }
}

/** Request selection only affects chat. Embeddings and STT explicitly resolve defaults. */
export function resolveProviders(): { primary: AiProvider } {
  const selected = aiSelection.getStore()
  if (!hasAiSelection() || !selected) return resolveDefaultProviders()
  const name = selected.provider ?? resolveDefaultProviders().primary.name
  let primary: AiProvider
  switch (name) {
    case 'venice': primary = veniceProvider(); break
    case 'morpheus': primary = morpheusProvider(); break
    case 'together': primary = togetherProvider(); break
    case 'openai':
    case 'custom':
      primary = {
        name, baseUrl: name === 'openai' ? 'https://api.openai.com/v1' : selected.baseUrl!,
        apiKey: '', chatModel: '', embeddingModel: '',
      }
  }
  // Older clients can send a saved managed model without naming a provider.
  // Keep the request selected for the legacy voice endpoint, while routing it
  // to the managed Venice default. Explicit personal-provider routes retain
  // their own selected model and key.
  const model = !selected.provider && primary.name === 'venice' ? primary.chatModel : (selected.model ?? primary.chatModel)
  primary = { ...primary, apiKey: selected.key ?? primary.apiKey, chatModel: model }
  if (primary.name === 'venice') primary.chatModel = veniceModel(primary.chatModel)
  if (!primary.apiKey) throw new AiSelectionError('No API key available for selected provider')
  return { primary }
}

/** The model id generations are tagged with (stored on the entry's AI metadata). */
export function activeChatModel(): string {
  return resolveProviders().primary.chatModel
}

/**
 * Ordered, de-duped list of chat models to try for a generation, primary first.
 *
 * For Morpheus this is `[MORPHEUS_CHAT_MODEL, ...MORPHEUS_CHAT_MODEL_FALLBACKS]`:
 * Morpheus per-model priority-gating means the primary slug can 503 while another
 * routable slug still serves, so the entry-AI generator walks this chain, moving to
 * the next slug only when the current one exhausts its retries. It is Morpheus-only
 * by design — there is NO cross-provider fallback, so journal content never leaves
 * the private gateway. For Together (or any non-Morpheus provider) it is just the
 * single configured model (no benefit / privacy reasons).
 */
export function chatModelChain(): string[] {
  const primary = resolveProviders().primary
  if (hasAiSelection() || primary.name !== 'morpheus') return [primary.chatModel]
  const fallbacks = (config.MORPHEUS_CHAT_MODEL_FALLBACKS ?? '')
    .split(',')
    .map(s => s.trim())
    .filter(Boolean)
  const chain: string[] = []
  for (const model of [primary.chatModel, ...fallbacks]) {
    if (!chain.includes(model)) chain.push(model)
  }
  return chain
}

/**
 * The provider + model for a LIVE VOICE turn. Selected by `VOICE_AI_PROVIDER`,
 * which is INDEPENDENT of the global `AI_PROVIDER`: voice has a hard latency
 * deadline (a slow turn is dead air on the call), so it
 * may need a different provider than the reflective/quality path. `VOICE_CHAT_MODEL`
 * overrides the chosen provider's voice default. ADR-0109.
 */
export function resolveVoiceProvider(): AiProvider {
  const name: AiProviderName =
    config.VOICE_AI_PROVIDER === 'morpheus' ? 'morpheus' :
    config.VOICE_AI_PROVIDER === 'venice' ? 'venice' : 'together'
  const base =
    name === 'morpheus' ? morpheusProvider() :
    name === 'venice' ? veniceProvider() : togetherProvider()
  const fallbackModel =
    name === 'morpheus' ? DEFAULT_VOICE_MORPHEUS_MODEL :
    name === 'venice' ? DEFAULT_VOICE_VENICE_MODEL : DEFAULT_VOICE_TOGETHER_MODEL
  const model = config.VOICE_CHAT_MODEL || fallbackModel
  return { ...base, chatModel: name === 'venice' ? veniceModel(model) : model }
}

// Together's serverless endpoints intermittently return these under load. They
// are explicitly retryable ("busy, ask again") — unlike 4xx (e.g. 400) which is
// a request problem and must NOT be retried.
const TRANSIENT_STATUSES = new Set([429, 500, 502, 503, 504])
const RETRY_ATTEMPTS = 3
const RETRY_BASE_BACKOFF_MS = 250
const REQUEST_TIMEOUT_MS = 30_000
// Transcription runs Whisper over a whole recording, which legitimately
// takes far longer than a chat turn — a multi-minute voice memo can exceed 30 s.
// Use a generous per-attempt bound so a slow-but-working transcription isn't
// aborted and turned into a spurious failure.
const TRANSCRIBE_TIMEOUT_MS = 120_000

const defaultSleep = (ms: number) => new Promise<void>(r => setTimeout(r, ms))

/**
 * fetch() hardened against transient upstream failures. Retries transient HTTP
 * statuses and thrown network/abort errors with exponential backoff, and bounds
 * each attempt with an AbortController timeout so a hung connection can't stall
 * the caller (critical for the live voice /llm turn). The timeout is cleared once
 * the response returns, so it bounds time-to-response, never a legitimate stream.
 * On give-up it returns the last transient Response (or rethrows the last error).
 */
export interface RetryOpts {
  transport?: (url: string, init: RequestInit) => Promise<Response>
  attempts?: number
  baseBackoffMs?: number
  timeoutMs?: number
  sleep?: (ms: number) => Promise<void>
}

export async function fetchWithRetry(
  url: string,
  // Either a static init or a factory that rebuilds it per attempt. A factory is
  // REQUIRED when the body is single-use once streamed (multipart FormData, a Blob,
  // or any stream) — reusing a consumed body on retry throws "body already used".
  init: RequestInit | (() => RequestInit),
  opts: RetryOpts = {},
): Promise<Response> {
  const attempts = opts.attempts ?? RETRY_ATTEMPTS
  const baseBackoff = opts.baseBackoffMs ?? RETRY_BASE_BACKOFF_MS
  const timeoutMs = opts.timeoutMs ?? REQUEST_TIMEOUT_MS
  const sleep = opts.sleep ?? defaultSleep
  const resolveInit = typeof init === 'function' ? init : () => init

  let lastErr: unknown
  for (let attempt = 1; attempt <= attempts; attempt++) {
    const controller = new AbortController()
    const timer = setTimeout(() => controller.abort(), timeoutMs)
    try {
      const res = await (opts.transport ?? fetch)(url, { ...resolveInit(), signal: controller.signal })
      if (TRANSIENT_STATUSES.has(res.status) && attempt < attempts) {
        // Drain the discarded body so the connection can be reused/freed.
        await res.body?.cancel().catch(() => {})
        await sleep(baseBackoff * 2 ** (attempt - 1))
        continue
      }
      return res
    } catch (err) {
      lastErr = err
      if (attempt >= attempts) throw err
      await sleep(baseBackoff * 2 ** (attempt - 1))
    } finally {
      clearTimeout(timer)
    }
  }
  throw lastErr ?? new Error('fetchWithRetry: exhausted attempts')
}

export async function streamToBuffer(stream: Readable): Promise<Buffer> {
  const chunks: Buffer[] = []
  for await (const chunk of stream) {
    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk as Uint8Array))
  }
  return Buffer.concat(chunks)
}

type WhisperSegment = { text?: string }
type WhisperResponse = { text?: string; segments?: WhisperSegment[]; duration?: number }

async function transcribeAudioTogether(
  buffer: Buffer,
  filename: string,
  opts: RetryOpts = {},
): Promise<string> {
  // Build a FRESH FormData per attempt: the multipart body is streamed and thus
  // single-use, so a retry must not reuse the already-consumed one.
  const makeInit = (): RequestInit => {
    const form = new FormData()
    // `model` MUST precede `file` so Together can dispatch the upload without
    // buffering the whole payload (per Together's API guidance).
    form.append('model', config.TOGETHER_WHISPER_MODEL)
    // `verbose_json` is required for CORRECTNESS, not just extra detail. With the
    // default `json` format, Together's Whisper returns only a SINGLE chunk's text
    // for any audio it internally splits into chunks — which happens whenever a
    // recording contains pauses/silence (i.e. essentially every real voice memo).
    // The rest is silently dropped, so a multi-minute entry comes back as ~40-80
    // words. `verbose_json` returns every segment, yielding the full transcript.
    // (Reproduced against whisper-large-v3: a 103s clip with pauses returned 81
    // words as `json` vs the full 180 words as `verbose_json`.)
    form.append('response_format', 'verbose_json')
    form.append('prompt', 'Transcribe the speech faithfully. Preserve the speaker’s words and meaning; do not summarize, omit, or invent content. Format the transcript for readability: use natural paragraph breaks when the topic changes or after a complete thought, separate distinct ideas with blank lines, and use Markdown headings, lists, or emphasis only when clearly appropriate to the spoken structure. Do not add a title, commentary, or code fence.')
    form.append('file', new Blob([buffer]), filename)
    return {
      method: 'POST',
      headers: { Authorization: `Bearer ${config.TOGETHER_AI_API_KEY}` },
      body: form,
    }
  }

  // Retry transient 429/5xx + network/timeout blips (Together's serverless Whisper
  // returns these under load) before surfacing a failure to the caller.
  const res = await fetchWithRetry(`${TOGETHER_BASE}/audio/transcriptions`, makeInit, {
    timeoutMs: TRANSCRIBE_TIMEOUT_MS,
    ...opts,
  })
  if (!res.ok) {
    throw new Error(`Together AI transcribe error ${res.status}: [upstream response omitted]`)
  }
  const data = (await observeUsage(res, 'together', config.TOGETHER_WHISPER_MODEL, false).json()) as WhisperResponse
  // Prefer the top-level text (verbose_json concatenates all segments into it);
  // fall back to stitching segments if a future API shape ever omits it. Either
  // way we keep the WHOLE transcript, never a single chunk.
  const fromText = (data.text ?? '').trim()
  const fromSegments = (data.segments ?? [])
    .map(s => (s.text ?? '').trim())
    .filter(Boolean)
    .join(' ')
    .trim()
  const transcript = fromText.length >= fromSegments.length ? fromText : fromSegments

  // Lightweight observability so any future truncation is visible in logs:
  // compare audio length against words returned (a tiny ratio = a regression).
  const words = transcript ? transcript.split(/\s+/).length : 0
  console.log(`[transcribeAudio] duration=${data.duration ?? '?'}s words=${words}`)

  return transcript
}

type VeniceTranscriptionResponse = { text?: string }

// Venice's transcription API only supports `json`/`text` response formats (no
// `verbose_json`), so there is no segment-stitching fallback here: it returns the
// whole transcript in `text` directly. Only reached when AI_PROVIDER=venice.
async function transcribeAudioVenice(
  buffer: Buffer,
  filename: string,
  opts: RetryOpts = {},
): Promise<string> {
  if (!config.VENICE_AI_API_KEY) {
    throw new Error('transcribeAudioVenice: no API key for provider=venice')
  }
  const makeInit = (): RequestInit => {
    const form = new FormData()
    form.append('model', config.VENICE_STT_MODEL ?? DEFAULT_VENICE_STT_MODEL)
    form.append('response_format', 'json')
    form.append('prompt', 'Transcribe the speech faithfully. Preserve the speaker’s words and meaning; do not summarize, omit, or invent content. Format the transcript for readability: use natural paragraph breaks when the topic changes or after a complete thought, separate distinct ideas with blank lines, and use Markdown headings, lists, or emphasis only when clearly appropriate to the spoken structure. Do not add a title, commentary, or code fence.')
    form.append('file', new Blob([buffer]), filename)
    return {
      method: 'POST',
      headers: { Authorization: `Bearer ${config.VENICE_AI_API_KEY}` },
      body: form,
    }
  }

  const res = await fetchWithRetry(
    `${config.VENICE_BASE_URL ?? DEFAULT_VENICE_BASE}/audio/transcriptions`,
    makeInit,
    { timeoutMs: TRANSCRIBE_TIMEOUT_MS, ...opts },
  )
  if (!res.ok) {
    logUsage('venice',config.VENICE_STT_MODEL ?? DEFAULT_VENICE_STT_MODEL,null)
    throw new Error(`Venice transcribe error ${res.status}: [upstream response omitted]`)
  }
  const data = await res.json() as VeniceTranscriptionResponse & { duration?:number; cost?:{usd?:number} }
  if (['usage','shadow','live'].includes(process.env.ARGO_AI_BILLING ?? '') && !data.duration && data.cost?.usd == null) {
    const seconds = await import('./audioExtractor.js').then(m => m.measuredAudioSeconds(buffer)).catch(()=>null)
    if (seconds) data.duration = seconds
  }
  logUsage('venice',config.VENICE_STT_MODEL ?? DEFAULT_VENICE_STT_MODEL, data.text?.trim() ? data : null)
  const transcript = (data.text ?? '').trim()
  const words = transcript ? transcript.split(/\s+/).length : 0
  console.log(`[transcribeAudioVenice] words=${words}`)
  return transcript
}

/**
 * Transcribe a clip with the active provider's speech-to-text backend
 * (ADR-0138). Venice when AI_PROVIDER=venice; Together otherwise, since Morpheus
 * has no STT endpoint of its own (unchanged from before ADR-0138).
 */
export async function transcribeAudio(
  buffer: Buffer,
  filename: string,
  opts: RetryOpts = {},
): Promise<string> {
  if (resolveDefaultProviders().primary.name === 'venice') {
    return transcribeAudioVenice(buffer, filename, opts)
  }
  return transcribeAudioTogether(buffer, filename, opts)
}

/**
 * Embed passages/documents. Inputs are sent verbatim — for the e5 family this
 * is correct (only queries take an instruction; passages stay raw).
 */
export async function embed(texts: string[]): Promise<number[][]> {
  // LIVE callers: ragStore.ts (RAG index + search) and cognitiveMap (beat dedupe).
  // Routes through the active provider so embeddings follow AI_PROVIDER.
  //
  // Dimension parity (as of ADR-0139): Morpheus BGE-M3 and Venice
  // text-embedding-bge-m3 both produce 1024-dim vectors, and a live probe on
  // 2026-08-30 found them bit-identical (cosine 1.0), matching the production
  // Chroma 1024-dim index. Switching between them is index-safe. Together's
  // legacy multilingual-e5-large-instruct (if someone sets AI_PROVIDER=together
  // with the matching .env model) is a DIFFERENT 1024-dim space and NOT
  // cross-compatible — re-indexing is required to leave or join it. See ADR-0139.
  const p = resolveDefaultProviders().primary
  if (!p.embeddingModel) {
    throw new Error(
      `${p.name} embed: no embedding model configured for provider=${p.name}. ` +
      `Set the matching *_EMBEDDING_MODEL env var (ADR-0139).`,
    )
  }
  const res = await fetchWithRetry(`${p.baseUrl}/embeddings`, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${p.apiKey}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({ model: p.embeddingModel, input: texts }),
  })
  if (!res.ok) {
    throw new Error(`${p.name} embed error ${res.status}: [upstream response omitted]`)
  }
  const data = (await observeUsage(res, p.name, p.embeddingModel, false).json()) as { data: Array<{ embedding: number[]; index: number }> }
  return data.data.sort((a, b) => a.index - b.index).map(d => d.embedding)
}

const E5_QUERY_TASK = 'Given a journal search query, retrieve the relevant past journal entries'

/**
 * Embed a retrieval query. e5-instruct models are trained to receive queries
 * wrapped as `Instruct: <task>\nQuery: <text>` (passages stay raw); applying it
 * only when the configured model is an e5-instruct keeps this a no-op for other
 * models. Query and passage embeddings must come from the same model to compare.
 */
export async function embedQuery(text: string): Promise<number[]> {
  const isE5Instruct = /e5.*instruct/i.test(resolveDefaultProviders().primary.embeddingModel)
  const input = isE5Instruct ? `Instruct: ${E5_QUERY_TASK}\nQuery: ${text}` : text
  const [vector] = await embed([input])
  return vector
}

/**
 * OpenAI-compatible chat completion against the single active provider (AI_PROVIDER).
 * NO cross-provider fallback: transient failures are retried against the SAME provider
 * by `fetchWithRetry`, then the response (ok or not) is returned to the caller. The
 * model defaults to the provider's configured chat model (`opts.model` overrides it).
 */
export async function chatCompletion(
  messages: Array<{ role: string; content: string }>,
  opts: {
    model?: string
    stream?: boolean
    response_format?: { type: string }
    /**
     * Target a specific provider instead of the global `AI_PROVIDER` one. The live
     * voice turn passes `resolveVoiceProvider()` so it can run on a fast provider
     * while summaries/text chat stay on the quality provider (ADR-0109).
     */
    provider?: AiProvider
    /**
     * Per-call retry/timeout budget. Defaults suit background work (3 attempts ×
     * 30s); the voice turn passes a far tighter budget because a slow turn is a
     * DROPPED CALL, not just a slow response.
     */
    retry?: RetryOpts
    /**
     * Model for the managed Venice provider (Argo's own key). Ignored for other
     * providers, which use different model ids, and for a caller's own key, whose
     * selected model is kept.
     */
    veniceModel?: string
    /**
     * Latency-tuned voice call turn: disables Venice's extra default system prompt
     * and web search/scraping overhead on managed and selected Venice calls.
     */
    fastVoice?: boolean
  } = {},
): Promise<Response> {
  const p = hasAiSelection() ? resolveProviders().primary : (opts.provider ?? resolveProviders().primary)
  if (!p.apiKey) {
    throw new Error(`chatCompletion: no API key for provider=${p.name}`)
  }
  const managedVenice = p.name === 'venice' && !aiSelection.getStore()?.key
  const requestedModel = managedVenice && opts.veniceModel
    ? opts.veniceModel
    : hasAiSelection() ? p.chatModel : (opts.model ?? p.chatModel)
  const model = p.name === 'venice' ? veniceModel(requestedModel) : requestedModel
  if (!model) throw new AiSelectionError('Selected provider requires a model')
  const body: Record<string, unknown> = { model, messages, stream: opts.stream ?? false }
  if (opts.stream && p.name !== 'custom') {
    body.stream_options = { include_usage: true }
  }
  if (opts.response_format) body.response_format = opts.response_format
  if (p.name === 'venice' && (hasAiSelection() || opts.fastVoice)) {
    body.venice_parameters = {
      enable_web_search: 'off',
      enable_web_scraping: false,
      ...(opts.fastVoice ? { include_venice_system_prompt: false } : {}),
    }
  }
  let response: Response
  try {
    response = await selectedAiRequest(p, 'chat/completions', {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${p.apiKey}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify(body),
    }, opts.retry)
  } catch (error) {
    logUsage(p.name, model, null)
    throw error
  }
  return observeUsage(response, p.name, model, opts.stream === true)
}

/** Errors contain neither credentials, endpoint URLs nor raw upstream bodies. */
async function selectedAiRequest(p: AiProvider, path: string, init: RequestInit, retry?: RetryOpts): Promise<Response> {
  const selected = hasAiSelection()
  try {
    const res = await fetchWithRetry(`${p.baseUrl.replace(/\/+$/, '')}/${path}`, {
      ...init, ...(selected ? { redirect: 'manual' as const } : {}),
    }, { ...retry, ...(p.name === 'custom' ? { transport: customAiFetch } : {}) })
    if (selected && !res.ok) {
      await res.body?.cancel().catch(() => {})
      return new Response(JSON.stringify({ error: 'Selected AI provider request failed' }), {
        status: res.status >= 400 ? res.status : 502,
        headers: { 'Content-Type': 'application/json' },
      })
    }
    if (selected) {
      const json = res.json.bind(res)
      Object.defineProperty(res, 'json', { configurable: true, value: async () => {
        try { return await json() }
        catch { throw new Error('Invalid selected AI provider response') }
      } })
    }
    return res
  } catch (error) {
    if (!selected) throw error
    throw new Error('Selected AI provider request failed')
  }
}

export interface AiModelInfo {
  id: string
  privacy?: string
  availableContextTokens?: number
  capabilities?: { e2ee?: boolean; tee?: boolean }
}

export async function listAiModels(): Promise<{ models: AiModelInfo[]; provider: string }> {
  const p = resolveProviders().primary
  if (!p.apiKey) throw new AiSelectionError('No API key available for selected provider')
  const res = await selectedAiRequest(p, 'models', {
    headers: { Authorization: `Bearer ${p.apiKey}` }, redirect: 'manual',
  })
  if (!res.ok) throw new Error('AI model discovery failed')
  try {
    const data = await res.json() as { data?: Array<{ id?: unknown; model_spec?: { privacy?: unknown; availableContextTokens?: unknown; capabilities?: { supportsE2EE?: unknown; supportsTeeAttestation?: unknown } } }> }
    if (!Array.isArray(data.data)) throw new Error()
    const models: AiModelInfo[] = data.data.filter(item => item && typeof item.id === 'string').map(item => {
      const model: AiModelInfo = { id: item.id as string }
      const spec = item.model_spec
      if (typeof spec?.privacy === 'string') model.privacy = spec.privacy
      if (typeof spec?.availableContextTokens === 'number' && Number.isFinite(spec.availableContextTokens)) model.availableContextTokens = spec.availableContextTokens
      const caps = spec?.capabilities
      if (typeof caps?.supportsE2EE === 'boolean' || typeof caps?.supportsTeeAttestation === 'boolean') {
        model.capabilities = {
          ...(typeof caps.supportsE2EE === 'boolean' ? { e2ee: caps.supportsE2EE } : {}),
          ...(typeof caps.supportsTeeAttestation === 'boolean' ? { tee: caps.supportsTeeAttestation } : {}),
        }
      }
      return model
    })
    return { models, provider: p.name }
  } catch { throw new Error('Invalid AI model discovery response') }
}
