import crypto from 'node:crypto'
import { Router, Request, Response } from 'express'
import admin from 'firebase-admin'
import { firebaseAuth, db } from '../middleware/firebaseAuth'
import { requireAiConsent } from '../middleware/requireAiConsent'
import { stageRecording, deleteStaging } from '../services/voiceRecordingStore'
import { PROMPTS } from '../services/prompts'
import type { ProfileFields } from '../services/profileContext'
import { hostedConversationBinding } from '../services/hostedConversation'
import { accountBackend, vaultConversation } from '../services/vault/accountBackend'
import {
  deleteRecordingPointer,
  isCallId,
  listRecordingPointers,
  writeRecordingPointer,
} from '../services/voiceRecordingPointers'
import { config } from '../config'
import { usageContext } from '../services/usageLog'
import { createSession, getSession, evictSession, evictByChatId } from '../services/voiceCallSessions'
import { decryptField } from '../crypto/fieldCipher'
import { searchChunks } from '../services/ragStore'
import { chatCompletion, resolveVoiceProvider } from '../services/aiClient'

export const vapiRouter = Router()

/** Longest client memory context accepted from the client; longer is truncated. */
const MEMORY_CONTEXT_MAX_CHARS = 8000

// ── call-config ──────────────────────────────────────────────────────────────

// Instant, LLM-free opening line. Deliberately generic (no journal-entry hook):
// building one would mean slicing raw RAG/focal-entry text, which risks an
// unnatural or garbled greeting with no model in the loop to phrase it. The
// model still gets the FULL context (name/focalEntry/todayContext) for its
// first real reply, so the entry-specific hook still happens, just one turn
// later, spoken naturally rather than templated. See callConfigHandler's
// firstMessage/firstMessageMode override for why this exists.
export function buildFirstMessage(name: string): string {
  const who = name.trim() ? `, ${name.trim()}` : ''
  return `Hi${who}. I'm your private AI journal companion. What's on your mind?`
}

// A deleted chat can be recreated at the same path. Bind a call token to the
// original document using Firestore's immutable, server-assigned create time.
// For an account on the vault the binding comes from the catalog item of the
// conversation instead (prefix "vault:"), with no Firestore read.
async function hostedChatCreation(uid: string, chatId: string): Promise<string | undefined> {
  const binding = await hostedConversationBinding(uid, chatId)
  // 'firestore' means a document without a create time, which was never accepted here.
  return binding === 'firestore' ? undefined : binding
}

/** True when a call binding was issued from the vault catalog. */
function isVaultBinding(binding: string): boolean {
  return binding.startsWith('vault:')
}

export async function callConfigHandler(req: Request, res: Response) {
  const chatId = (req.body?.chatId as string | undefined) ?? ''

  const uid = (req as any).uid
  const chatCreatedAt = await hostedChatCreation(uid, chatId)
  if (!chatCreatedAt) {
    res.status(403).json({ error: 'Hosted AI is unavailable for this conversation' })
    return
  }

  const baseUrl =
    config.NODE_ENV === 'production'
      ? 'https://api.luminalog.com'
      : `http://localhost:${config.PORT}`

  // Zero-knowledge: the client sends its RAG context as PLAINTEXT (built on-device,
  // like the text-chat path). We bake it into the assistant's system prompt here so
  // Vapi carries it into every turn — the server never decrypts mid-call.
  //
  // We inject the per-call personalized prompt via a Vapi TEMPLATE VARIABLE, not a
  // `model` override. The dashboard assistant's system prompt is literally
  // `{{systemPrompt}}`; Vapi substitutes this value at call time. Model + provider +
  // params live entirely on the dashboard (ADR-0077). We must NOT send `model` here:
  // Vapi validates any `assistantOverrides.model` as a COMPLETE model object and rejects
  // the call with `model.provider must be one of…` (a 400 "Call failed") if provider is
  // absent — it does not deep-merge a bare `messages` override. Prompt text stays in
  // prompts.ts.
  const name = (req.body?.name as string | undefined) ?? ''
  const bio = (req.body?.bio as string | undefined) ?? ''
  const profile = (req.body?.profile as ProfileFields | undefined) ?? {}
  const ragContext = (req.body?.ragContext as string | undefined) ?? ''
  const focalEntry = (req.body?.focalEntry as string | undefined) || undefined
  // Today's entries, fetched client-side straight from the local DB (not RAG) so they are
  // always complete and current.
  const todayContext = (req.body?.todayContext as string | undefined) ?? ''
  // Client-built memory context (for example, user facts), assembled on device.
  // Capped so an oversized block cannot crowd the rest of the system prompt; the
  // cap covers both the DEK session and the legacy baked prompt.
  const rawMemory = req.body?.memoryContext
  const memoryContext = (typeof rawMemory === 'string' ? rawMemory.slice(0, MEMORY_CONTEXT_MAX_CHARS) : '') || undefined
  // Device-local wall clock at call start; anchors the assistant's "today"/"now" against
  // the local timestamps the client stamped onto each entry block.
  const currentDateTime = (req.body?.now as string | undefined) || undefined

  // Base assistant overrides shared by both paths (custom-LLM proxy and legacy
  // baked-prompt). Model routing is layered on below.
  // A vault account has no chat document the webhook could read to find the owner,
  // so the owner travels in the call metadata. It is a claim, not a credential: the
  // webhook accepts it only after the catalog confirms that uid owns the conversation.
  const onVault = isVaultBinding(chatCreatedAt)
  const assistantOverrides: Record<string, unknown> = {
    // chatId lets the end-of-call webhook associate transcript + recording.
    metadata: onVault ? { chatId, vaultUid: uid } : { chatId },
    // Record the call so we can offer playback on the detail page.
    artifactPlan: { recordingEnabled: true },
    // Deliver the end-of-call report to our webhook (belt-and-suspenders with
    // the dashboard assistant config).
    server: { url: `${baseUrl}/v1/vapi/webhook`, secret: config.VAPI_WEBHOOK_SECRET },
    serverMessages: ['end-of-call-report'],
    // PlayHT/jennifer raised `playht-unknown-error` on the first message and
    // ended the call in ~0s. Vapi's native TTS needs no third-party account.
    voice: { provider: 'vapi', voiceId: 'Elliot' },
    transcriber: { provider: 'deepgram', model: 'nova-2' },
    // The opening line is spoken by Vapi's TTS directly, NOT generated by our
    // custom-LLM proxy: `assistant-speaks-first` fires it the instant the call
    // connects, with no RAG, no LLM round trip, and no dependence on Vapi's
    // turn-taking/endpointing engine at all. Production logs showed why this
    // matters: when the previous (LLM-generated) opening turn was still
    // in-flight and the user kept talking, Vapi repeatedly abandoned it and
    // opened a NEW turn for the extended transcript (confirmed: ~18% of turns
    // superseded before resolving, one call hit 5 in a row), and each restart
    // pays the full RAG+LLM cost again, stacking to 20-30s before anything was
    // heard. A static firstMessage can't be delayed or superseded by user
    // speech because it never goes through that pipeline. Overrides whatever
    // firstMessageMode the dashboard assistant has (ADR-0153).
    firstMessage: buildFirstMessage(name),
    firstMessageMode: 'assistant-speaks-first',
  }

  // Custom-LLM proxy path (ADR-0091): the client passes its DEK so the server can
  // run per-turn RAG over the user's PAST entries on Morpheus. We mint a per-call
  // token, hold the DEK in RAM keyed by it, and route Vapi at our /llm/<token>
  // proxy for the completion. NO `variableValues.systemPrompt` — the proxy builds
  // the system prompt fresh each turn.
  const dekB64 = req.body?.dek as string | undefined
  if (dekB64) {
    // Vault account: the server reads no journals, so it needs no key. The key the
    // client sent is neither decoded nor kept, and the passages the client resolved
    // itself (ragContext) are held for the call instead of per-turn retrieval.
    const dek = onVault ? Buffer.alloc(0) : Buffer.from(dekB64, 'base64')
    const token = createSession({
      uid,
      chatId,
      chatCreatedAt,
      dek,
      ...(onVault ? { ragContext } : {}),
      name,
      bio,
      profile,
      todayContext,
      memoryContext,
      focalEntry,
      now: currentDateTime,
    })
    assistantOverrides.model = {
      provider: 'custom-llm',
      url: `${baseUrl}/v1/vapi/llm/${token}/chat/completions`,
      model: 'custom',
    }
    res.json({
      publicKey: config.VAPI_PUBLIC_KEY,
      assistantId: config.VAPI_ASSISTANT_ID || undefined,
      assistantOverrides,
    })
    return
  }

  // Legacy back-compat path (no DEK): bake the client-built RAG context into the
  // dashboard prompt's `{{systemPrompt}}` placeholder via a Vapi template variable.
  // We must NOT send `model` here — Vapi validates any `assistantOverrides.model`
  // as a COMPLETE model object (ADR-0077).
  const systemPrompt = PROMPTS.voiceChat(name, bio, profile, ragContext, focalEntry, currentDateTime, todayContext, memoryContext)
  assistantOverrides.variableValues = { systemPrompt }
  res.json({
    publicKey: config.VAPI_PUBLIC_KEY,
    assistantId: config.VAPI_ASSISTANT_ID || undefined,
    assistantOverrides,
  })
}

// Voice calls send name/bio/profile/RAG context to the Anthropic-powered assistant,
// so gate on AI-data-sharing consent like the other /v1/ai routes (defense in depth;
// the client ConsentGate already blocks the UI path until consent is recorded).
vapiRouter.post('/call-config', firebaseAuth, requireAiConsent, callConfigHandler)

// ── custom-LLM proxy (per-turn RAG on Morpheus) ───────────────────────────────

interface OpenAIMessage { role?: string; content?: string }

// Hard ceiling on how long per-turn RAG may add to a voice turn. Vapi ends the
// call with `custom-llm-llm-failed` when a turn is too slow, and the RAG step
// (embed + Chroma + Firestore + decrypt) can spike far past its typical ~1.7s.
// If it doesn't finish in time we proceed with NO memory context rather than let
// a slow turn drop the call — the underlying promise keeps running (fail-soft) but
// no longer blocks the response. ADR-0093.
const RAG_BUDGET_MS = 1500

// Voice-turn fetch budget. The DEFAULT budget in aiClient (3 attempts × 30s) is
// sized for background work and is actively harmful here: against a hung upstream
// it blocks a voice turn for up to 90.75s, so Vapi has long since killed the call
// as `custom-llm-llm-failed`. A voice turn has a hard deadline (~20s at Vapi), so
// bound it well inside that: 2 attempts × 6s + 150ms backoff ≈ 12.15s worst case,
// while still leaving ~3x headroom over the measured 2.06s p100 TTFB. ADR-0109.
const VOICE_FETCH_TIMEOUT_MS = 6_000
const VOICE_FETCH_ATTEMPTS = 2
const VOICE_FETCH_BACKOFF_MS = 150

// Mid-stream idle ceiling. `fetchWithRetry`'s timeout only bounds time-to-HEADERS;
// once the upstream responds it is cleared, so a provider that sends headers and
// then stalls would leave `reader.read()` awaiting forever and the turn would never
// complete. Cut the stream loose after this long with no bytes. ADR-0109.
const VOICE_STREAM_IDLE_MS = 8_000

/** Resolve to `p`, or to `fallback` if `p` hasn't settled within `ms`. */
function withBudget<T>(p: Promise<T>, ms: number, fallback: T): Promise<T> {
  return Promise.race([
    p.catch(() => fallback),
    new Promise<T>(resolve => setTimeout(() => resolve(fallback), ms)),
  ])
}

// Conversational filler that carries no retrieval signal. Running the full RAG
// step (embed → Chroma → Firestore → decrypt) for "yeah" spends up to RAG_BUDGET_MS
// of dead air to retrieve nothing useful, on a turn where the user most expects an
// instant reply.
const BACKCHANNEL_WORDS = new Set([
  'yeah', 'yes', 'yep', 'yup', 'no', 'nope', 'ok', 'okay', 'sure', 'right',
  'mhm', 'mm', 'mmhmm', 'uh', 'uhhuh', 'huh', 'oh', 'ah', 'hm', 'hmm', 'um', 'er',
  'thanks', 'thank', 'you', 'cool', 'nice', 'wow', 'true', 'exactly', 'totally',
  'i', 'see', 'got', 'it', 'good', 'great', 'fine', 'well', 'so', 'and',
])

/**
 * True when the user's turn is pure backchannel ("yeah", "mhm", "got it") and so
 * cannot usefully drive semantic retrieval. Deliberately CONSERVATIVE: it only
 * fires on turns of ≤3 words where EVERY word is filler, so a short but real
 * question ("what about mom?", "why though?") still gets full RAG. ADR-0109.
 */
export function isBackchannel(text: string): boolean {
  const words = text
    .toLowerCase()
    .replace(/[^a-z\s']/g, ' ')
    .split(/\s+/)
    .filter(Boolean)
  if (words.length === 0) return true
  if (words.length > 3) return false
  return words.every(w => BACKCHANNEL_WORDS.has(w.replace(/'/g, '')))
}

/**
 * Per-turn semantic RAG over the user's PAST journal entries. Fail-soft: ANY
 * error (embedding, Chroma, Firestore, decryption) returns '' so the call keeps
 * going with no memory context rather than dropping. Dedupes hits by entryId
 * (whole-entry context, ignoring chunkIndex — ADR-0091), enforces tenant
 * isolation (`userId === uid`), and decrypts with the in-RAM DEK.
 */
async function buildPastRagContext(
  uid: string,
  dek: Buffer,
  query: string,
  database = db,
): Promise<string> {
  if (!query.trim()) return ''
  try {
    const topK = (config as any).RAG_TOP_K ?? 6
    const hits = await searchChunks(uid, query, topK)
    // Dedupe entryIds, preserving best-score order (searchChunks returns hits
    // best-first).
    const seen = new Set<string>()
    const entryIds: string[] = []
    for (const h of hits) {
      if (h.entryId && !seen.has(h.entryId)) {
        seen.add(h.entryId)
        entryIds.push(h.entryId)
      }
    }

    const blocks: string[] = []
    for (const entryId of entryIds) {
      try {
        const snap = await database.collection('journals').doc(entryId).get()
        const data = snap.data()
        // Tenant isolation: never surface another user's entry, even on a stray hit.
        if (!data || data.userId !== uid) continue
        const content = data.content ? decryptField(data.content, dek, 'journals.content') : ''
        if (!content.trim()) continue
        let title = ''
        if (data.title) {
          try { title = decryptField(data.title, dek, 'journals.title') } catch { title = '' }
        }
        blocks.push(title.trim() ? `${title.trim()}\n${content.trim()}` : content.trim())
      } catch {
        // Skip an entry we can't fetch/decrypt; keep the rest.
        continue
      }
    }
    return blocks.join('\n\n---\n\n')
  } catch {
    return ''
  }
}

/**
 * DIAGNOSTIC (voice cut-off investigation). Meters the OpenAI SSE stream we relay
 * to Vapi WITHOUT altering or storing it: counts assistant content characters and
 * delta chunks, and captures the terminal `finish_reason`. It never logs or
 * retains the text — only lengths — so it is safe on the zero-knowledge path.
 *
 * Why: our logs previously recorded only raw BYTES relayed, which conflates SSE
 * framing overhead (~200-280 bytes/token) with actual spoken content, and could
 * not distinguish "the model stopped early" (`finish_reason: length`) from "the
 * model finished but the speech was cut".
 */
class SseContentMeter {
  private decoder = new TextDecoder()
  private buf = ''
  chars = 0
  chunks = 0
  finish: string | null = null
  /**
   * The actual assistant text relayed so far. Used to resolve a turn's
   * `pendingTurn.textPromise` so a coalesced duplicate request gets the exact
   * words the original connection spoke, not just a character count.
   */
  text = ''

  push(bytes: Uint8Array): void {
    this.buf += this.decoder.decode(bytes, { stream: true })
    let idx: number
    while ((idx = this.buf.indexOf('\n')) !== -1) {
      const line = this.buf.slice(0, idx).trim()
      this.buf = this.buf.slice(idx + 1)
      if (!line.startsWith('data:')) continue
      const payload = line.slice(5).trim()
      if (!payload || payload === '[DONE]') continue
      try {
        const choice = JSON.parse(payload)?.choices?.[0]
        const content = choice?.delta?.content
        if (typeof content === 'string' && content.length > 0) {
          this.chars += content.length
          this.chunks++
          this.text += content
        }
        if (choice?.finish_reason) this.finish = String(choice.finish_reason)
      } catch {
        // Keep-alive comment or a payload we don't recognize — metering only.
      }
    }
    // A stream that never emits a newline must not grow the buffer unbounded.
    if (this.buf.length > 64 * 1024) this.buf = ''
  }
}

// One OpenAI-shaped streaming chunk carrying a spoken line, followed by [DONE].
// Used as the graceful fallback when Morpheus is unavailable (no cross-provider
// fallback — strict privacy). Written directly to the SSE response.
function writeGracefulCompletion(res: Response, text: string): void {
  const chunk = {
    id: 'chatcmpl-fallback',
    object: 'chat.completion.chunk',
    choices: [{ index: 0, delta: { content: text }, finish_reason: 'stop' }],
  }
  res.write(`data: ${JSON.stringify(chunk)}\n\n`)
  res.write('data: [DONE]\n\n')
  res.end()
}

// Measured production latency (see ADR-0109 + the retry-storm investigation):
// a backchannel-skip turn's LLM TTFB alone runs ~1.4-1.8s, and a turn that
// pays for RAG stacks another ~0.6-1.5s on top, landing at ~2.2-3.3s to first
// real content. Vapi's (undocumented) hang detector reacts to silence within
// ~2-3s by abandoning the request and opening a brand-new one for the same
// unresolved turn. This delay is deliberately BELOW that danger zone but ABOVE
// most single-LLM-TTFB turns: fast turns finish and are cancelled before it
// ever fires (no filler spoken), while the slower RAG-bearing tail still gets
// audio in time to keep Vapi from bailing.
const TURN_FILLER_DELAY_MS = 1_500

// Spoken only when a turn is actually slow (see TURN_FILLER_DELAY_MS above),
// never as a reflexive verbal tic on every turn. Short, complete acknowledgment
// words rather than a disfluency like "um"/"hm": those read as a stutter when
// they're the first thing spoken on every other turn. Rotated by turn sequence
// (not random) so consecutive slow turns in the same call don't repeat the same
// word. NOT a `finish_reason` chunk: the stream stays open and the real content
// follows in the same SSE response.
const TURN_FILLER_PHRASES = ['Got it. ', 'I see. ', 'Right. ', 'Sure. ']

function writeFillerChunk(res: Response, text: string): void {
  const chunk = {
    id: 'chatcmpl-filler',
    object: 'chat.completion.chunk',
    choices: [{ index: 0, delta: { content: text }, finish_reason: null }],
  }
  res.write(`data: ${JSON.stringify(chunk)}\n\n`)
}

/**
 * Vapi custom-LLM endpoint. OpenAI-compatible: Vapi POSTs `{ messages, stream }`
 * each turn and expects a STANDARD OpenAI SSE stream back. UNLIKE chat.ts (which
 * reshapes deltas to `{delta}` for the app), we pass the upstream Morpheus SSE
 * bytes through VERBATIM. No firebaseAuth — the unguessable per-call token is the
 * credential. Fully guarded: no async throw may escape.
 */
const TURN_FAILED_LINE = "Sorry, I'm having a moment, could you say that again?"

export async function llmProxyHandler(req: Request, res: Response, database = db): Promise<void> {
  // Set once we register this turn as the session's in-flight/cached generation,
  // so the outer catch can still unblock any joined duplicate if something
  // throws unexpectedly after registration.
  let resolveTurnText: ((text: string) => void) | undefined
  // Set once the SSE stream opens, so the outer catch can cancel a pending
  // filler timer if something throws unexpectedly after that point.
  let cancelFiller: (() => void) | undefined
  try {
    const token = String(req.params.token)
    const session = getSession(token)
    if (!session) {
      res.status(401).json({ error: 'invalid or expired call token' })
      return
    }

    const current = await hostedChatCreation(session.uid, session.chatId)
    if (!current || current !== session.chatCreatedAt || getSession(token) !== session) {
      evictSession(token)
      res.status(403).json({ error: 'Hosted AI is unavailable for this conversation' })
      return
    }

    const turnStart = Date.now()
    const inbound: OpenAIMessage[] = Array.isArray(req.body?.messages) ? req.body.messages : []
    // The RAG query is the latest user turn.
    const lastUser = [...inbound].reverse().find(m => m?.role === 'user')
    const query = String(lastUser?.content ?? '')
    // Fingerprints an unresolved turn by its exact replayed history. Vapi retries
    // an unresolved turn by sending the SAME messages array again (see the
    // retry-storm dedup below), so an unchanged fingerprint means "this is a
    // retry of a turn we've already seen," not a new user turn.
    const turnFingerprint = JSON.stringify(inbound)

    // DIAGNOSTIC (voice cut-off investigation). Vapi replays the conversation so
    // far on every turn, and the assistant messages it replays are what was
    // actually SPOKEN. So the previous turn's spoken length arrives here, and we
    // can compare it against what we streamed for that turn: a SHORTER echo means
    // the speech was cut mid-turn (barge-in / TTS abort), a matching one means the
    // audio played through and any cut-off lives further downstream (client audio).
    // Lengths only — no content is logged. See the ADR for this investigation.
    const chatTag = session.chatId.slice(0, 8)
    const seq = (session.turnSeq = (session.turnSeq ?? 0) + 1)
    const lastAssistant = [...inbound].reverse().find(m => m?.role === 'assistant')
    const echoedChars = String(lastAssistant?.content ?? '').length
    const prevStreamedChars = session.lastStreamedChars ?? -1
    const cutBy =
      prevStreamedChars > 0 && echoedChars > 0 ? prevStreamedChars - echoedChars : 0
    console.log(
      `[vapi/llm] turn in chat=${chatTag} seq=${seq} msgs=${inbound.length} ` +
        `echoedAsstChars=${echoedChars} prevStreamedChars=${prevStreamedChars}` +
        (cutBy > 0 ? ` SPEECH_CUT_BY=${cutBy}` : ''),
    )

    // Open the SSE stream. A filler line fires ONLY if the turn is still silent
    // after TURN_FILLER_DELAY_MS (see constant above): most turns finish first
    // and this timer is cancelled, unspoken. `cancelFiller()` MUST be called on
    // every exit path below before writing real/failure content, or a late timer
    // firing after `res.end()` would write to an already-closed stream.
    res.setHeader('Content-Type', 'text/event-stream')
    res.setHeader('Cache-Control', 'no-cache')
    res.setHeader('Connection', 'keep-alive')
    res.flushHeaders()
    const fillerTimer = setTimeout(() => {
      writeFillerChunk(res, TURN_FILLER_PHRASES[(seq - 1) % TURN_FILLER_PHRASES.length])
    }, TURN_FILLER_DELAY_MS)
    cancelFiller = () => clearTimeout(fillerTimer)

    // DIAGNOSTIC (retry-storm investigation). Confirms whether Vapi actually
    // abandons/closes an earlier request's socket when it opens a retry for the
    // same turn, or leaves it open. `req.on` is absent on plain test doubles, so
    // this is guarded rather than assumed.
    if (typeof (req as any).on === 'function') {
      (req as any).on('close', () => {
        console.log(`[vapi/llm] connection closed chat=${chatTag} seq=${seq}`)
      })
    }

    // Retry-storm dedup: Vapi's custom-LLM connector can decide a turn is
    // unresolved and open a BRAND NEW request carrying the identical `messages`
    // history rather than waiting on the one already in flight. Previously every
    // one of those retries re-ran RAG and paid for a fresh, independent (and
    // non-deterministic) completion: up to 9 in production for a single turn.
    // A matching fingerprint means this IS that retry: join the existing
    // generation's promise instead of starting over. The promise is left on the
    // session after it resolves, so a LATE duplicate arriving after the turn
    // already completed still gets the identical cached answer.
    if (session.pendingTurn?.fingerprint === turnFingerprint) {
      console.log(`[vapi/llm] turn DEDUPED chat=${chatTag} seq=${seq}, joining in-flight/cached generation`)
      const text = await session.pendingTurn.textPromise
      cancelFiller()
      writeGracefulCompletion(res, text)
      return
    }
    let resolved = false
    const textPromise = new Promise<string>(resolve => {
      resolveTurnText = (text: string) => {
        if (resolved) return
        resolved = true
        resolve(text)
      }
    })
    session.pendingTurn = { fingerprint: turnFingerprint, textPromise }

    // Bound the RAG step so a slow embed/Chroma/Firestore turn can't stall the
    // reply past Vapi's custom-LLM timeout (which shows up as an instant "Call
    // ended" on-device). Fail-soft to no context on timeout. ADR-0093.
    // Pure backchannel ("yeah", "mhm") skips retrieval entirely — it can't produce
    // a useful query, so paying up to RAG_BUDGET_MS for it is pure dead air on the
    // turn where the user most expects an instant reply. ADR-0109.
    // Vault account: no retrieval on the server at all (no vector search, no
    // journals read, no decryption). The context is what the client sent at call start.
    const onVault = isVaultBinding(current)
    const skipRag = onVault || isBackchannel(query)
    const ragStart = Date.now()
    const ragContext = onVault
      ? (session.ragContext ?? '')
      : skipRag
        ? ''
        : await withBudget(
            buildPastRagContext(session.uid, session.dek, query, database),
            RAG_BUDGET_MS,
            '',
          )
    const ragMs = Date.now() - ragStart

    const systemPrompt = PROMPTS.voiceChat(
      session.name,
      session.bio,
      session.profile,
      ragContext,
      session.focalEntry,
      session.now,
      session.todayContext,
      session.memoryContext,
    )
    // Keep the user/assistant turns Vapi sends; drop any inbound system message
    // (we own the system prompt).
    const history = inbound
      .filter(m => m?.role === 'user' || m?.role === 'assistant')
      .map(m => ({ role: String(m.role), content: String(m.content ?? '') }))
    // A call's opening turn arrives with NO prior user/assistant history, which
    // would leave `messages` as system-only. Venice's OpenAI→Gemini translation
    // drops a system-only payload into an EMPTY `contents` array, which Vertex
    // rejects with 400 "at least one contents field is required" (confirmed in
    // production logs). Seed a neutral trigger turn so `contents` is never empty;
    // PROMPTS.voiceChat's OPENING instruction tells the model how to use it.
    if (history.length === 0) history.push({ role: 'user', content: '(call connected)' })
    const messages = [{ role: 'system', content: systemPrompt }, ...history]

    // Voice is latency-critical and picks its provider independently of the global
    // AI_PROVIDER (ADR-0109): a slow or unavailable model here is a DROPPED CALL.
    const provider = resolveVoiceProvider()
    const llmStart = Date.now()
    let aiRes: Awaited<ReturnType<typeof chatCompletion>>
    try {
      aiRes = await usageContext.run({ uid: session.uid, route: '/v1/vapi/llm' }, () => chatCompletion(messages, {
        stream: true,
        provider,
        retry: {
          attempts: VOICE_FETCH_ATTEMPTS,
          timeoutMs: VOICE_FETCH_TIMEOUT_MS,
          baseBackoffMs: VOICE_FETCH_BACKOFF_MS,
        },
      }))
    } catch (err) {
      console.error(
        `[vapi/llm] turn FAILED provider=${provider.name} model=${provider.chatModel} ` +
          `ragMs=${ragMs}${skipRag ? '(skipped)' : ''} llmMs=${Date.now() - llmStart} threw`,
        err,
      )
      cancelFiller()
      resolveTurnText!(TURN_FAILED_LINE)
      writeGracefulCompletion(res, TURN_FAILED_LINE)
      return
    }
    const ttfbMs = Date.now() - llmStart

    // Pre-stream upstream failure → fail-soft, NO cross-provider retry mid-call.
    // Log the BODY, not just the status: a bare "503" hid a total model outage
    // ("capacity is reserved for priority models") for weeks. ADR-0109.
    if (!aiRes.ok || !aiRes.body) {
      const detail = await aiRes.text().catch(() => '<unreadable>')
      console.error(
        `[vapi/llm] turn FAILED provider=${provider.name} model=${provider.chatModel} ` +
          `status=${aiRes.status} ragMs=${ragMs}${skipRag ? '(skipped)' : ''} ttfbMs=${ttfbMs} ` +
          `body=${detail.slice(0, 300)}`,
      )
      cancelFiller()
      resolveTurnText!(TURN_FAILED_LINE)
      writeGracefulCompletion(res, TURN_FAILED_LINE)
      return
    }
    // A real, ok streaming response is imminent: cancel the filler timer now
    // rather than waiting for the first byte, so it can't fire mid-relay.
    cancelFiller()

    // Per-turn latency telemetry. Previously the proxy logged ONLY errors, so there
    // was no way to see turn latency creeping toward Vapi's deadline. ADR-0109.
    console.log(
      `[vapi/llm] turn ok chat=${chatTag} seq=${seq} provider=${provider.name} model=${provider.chatModel} ` +
        `ragMs=${ragMs}${skipRag ? '(skipped)' : ''} ttfbMs=${ttfbMs} preLlmMs=${llmStart - turnStart}`,
    )

    // Pass the upstream OpenAI SSE bytes through verbatim. Vapi's custom-LLM
    // expects the standard `data: {choices:[{delta:{content}}]}` + `[DONE]` shape,
    // which Morpheus already emits — so we do NOT reshape.
    const reader = (aiRes.body as any).getReader()
    const meter = new SseContentMeter()
    let bytes = 0
    try {
      while (true) {
        // Race each read against the idle ceiling. Without this a provider that
        // sends headers then stalls parks this await forever, the response never
        // ends, and the turn hangs until Vapi kills the call. ADR-0109.
        const IDLE = Symbol('idle')
        let idleTimer: NodeJS.Timeout | undefined
        const next = await Promise.race([
          reader.read(),
          new Promise<typeof IDLE>(resolve => {
            idleTimer = setTimeout(() => resolve(IDLE), VOICE_STREAM_IDLE_MS)
          }),
        ]).finally(() => clearTimeout(idleTimer))

        if (next === IDLE) {
          console.error(
            `[vapi/llm] stream idle >${VOICE_STREAM_IDLE_MS}ms — cutting turn loose ` +
              `provider=${provider.name} model=${provider.chatModel} bytes=${bytes}`,
          )
          // Cancel upstream so the socket isn't leaked, then close cleanly. If we
          // never relayed anything, give Vapi a spoken line rather than silence.
          await reader.cancel().catch(() => {})
          session.lastStreamedChars = meter.chars
          if (bytes === 0) {
            resolveTurnText!(TURN_FAILED_LINE)
            writeGracefulCompletion(res, TURN_FAILED_LINE)
          } else {
            resolveTurnText!(meter.text)
            res.write('data: [DONE]\n\n')
            res.end()
          }
          return
        }

        const { done, value } = next as { done: boolean; value?: Uint8Array }
        if (done) break
        if (value) {
          bytes += value.byteLength
          // Relay VERBATIM first; metering never touches what Vapi receives.
          res.write(Buffer.from(value))
          meter.push(value)
        }
      }
      res.end()
      session.lastStreamedChars = meter.chars
      resolveTurnText!(meter.text)
      console.log(
        `[vapi/llm] turn streamed chat=${chatTag} seq=${seq} bytes=${bytes} ` +
          `contentChars=${meter.chars} deltas=${meter.chunks} finish=${meter.finish ?? 'none'} ` +
          `totalMs=${Date.now() - turnStart}`,
      )
    } catch (err) {
      // Mid-stream failure after headers are already sent: end gracefully.
      console.error('[vapi/llm] stream relay failed', err)
      resolveTurnText!(meter.text || TURN_FAILED_LINE)
      try { res.end() } catch {}
    }
  } catch (err) {
    console.error('[vapi/llm]', err)
    cancelFiller?.()
    resolveTurnText?.(TURN_FAILED_LINE)
    if (res.headersSent) {
      try { res.end() } catch {}
    } else {
      res.status(500).json({ error: 'llm proxy failed' })
    }
  }
}

// No firebaseAuth: the per-call token in the path is the credential (Vapi cannot
// carry a Firebase ID token).
vapiRouter.post('/llm/:token/chat/completions', (req: Request, res: Response) => llmProxyHandler(req, res))

// ── webhook (call-ended transcript + recording persistence) ───────────────────

export interface ParsedWebhook {
  type: string
  chatId: string
  callId: string
  endedReason: string
  rawTranscript: string
  recordingUrl: string
  durationSeconds: number | null
  /** Owner claimed in the call metadata of a vault account. Empty otherwise. Verified before use. */
  vaultUid: string
}

// Vapi wraps server messages under `message`; older/manual payloads are flat.
export function parseWebhookMessage(body: any): ParsedWebhook {
  const m = body?.message ?? body ?? {}
  const transcript =
    typeof m.transcript === 'string'
      ? m.transcript
      : typeof m.artifact?.transcript === 'string'
        ? m.artifact.transcript
        : ''

  // Prefer explicit durationSeconds field; fall back to startedAt/endedAt diff.
  let durationSeconds: number | null = null
  if (typeof m.durationSeconds === 'number' && m.durationSeconds > 0) {
    durationSeconds = m.durationSeconds
  } else if (typeof m.call?.startedAt === 'string' && typeof m.call?.endedAt === 'string') {
    const start = Date.parse(m.call.startedAt)
    const end = Date.parse(m.call.endedAt)
    if (!isNaN(start) && !isNaN(end) && end > start) {
      durationSeconds = (end - start) / 1000
    }
  }

  return {
    type: m.type ?? '',
    chatId:
      m.call?.metadata?.chatId ??
      m.call?.assistantOverrides?.metadata?.chatId ??
      m.assistant?.metadata?.chatId ??
      m.metadata?.chatId ??
      '',
    vaultUid: String(
      m.call?.metadata?.vaultUid ??
      m.call?.assistantOverrides?.metadata?.vaultUid ??
      m.assistant?.metadata?.vaultUid ??
      m.metadata?.vaultUid ??
      '',
    ),
    callId: m.call?.id ?? '',
    endedReason: m.endedReason ?? '',
    rawTranscript: transcript,
    // The string URL is at artifact.recordingUrl; artifact.recording is an OBJECT
    // ({ stereoUrl, mono: { combinedUrl, ... } }), so prefer the explicit strings.
    recordingUrl:
      m.recordingUrl ??
      m.artifact?.recordingUrl ??
      m.artifact?.recording?.mono?.combinedUrl ??
      m.artifact?.recording?.stereoUrl ??
      m.stereoRecordingUrl ??
      '',
    durationSeconds,
  }
}

const GRAPH_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

async function updateChatWithGraphRegistry(
  database: typeof db,
  chatId: string,
  expectedUid: string,
  fields: Record<string, unknown>,
): Promise<{ ok: true; data: Record<string, any> } | { ok: false }> {
  const chatRef = database.collection('chats').doc(chatId)
  const registryRef = database
    .collection('userFacts')
    .doc(expectedUid)
    .collection('graphSourceRegistry')
    .doc(`chat_${chatId}`)

  return database.runTransaction(async tx => {
    const [chatSnap, registrySnap] = await Promise.all([tx.get(chatRef), tx.get(registryRef)])
    const chatData = chatSnap.data()
    if (!chatData || chatData.userId !== expectedUid) return { ok: false as const }
    const regData = registrySnap.exists ? registrySnap.data() : undefined
    if (regData?.deleted === true) return { ok: false as const }

    if (registrySnap.exists) {
      tx.update(chatRef, {
        ...fields,
        graphSourceGeneration: admin.firestore.FieldValue.increment(1),
      })
      tx.update(registryRef, {
        generation: admin.firestore.FieldValue.increment(1),
      })
    } else {
      const incarnation =
        typeof chatData.graphSourceIncarnation === 'string' && GRAPH_UUID_RE.test(chatData.graphSourceIncarnation)
          ? chatData.graphSourceIncarnation
          : crypto.randomUUID().toLowerCase()
      const prevGen = chatData.graphSourceGeneration
      const nextGen = Number.isInteger(prevGen) && prevGen >= 1 ? prevGen + 1 : 1
      tx.update(chatRef, {
        ...fields,
        graphSourceIncarnation: incarnation,
        graphSourceGeneration: nextGen,
      })
      tx.set(registryRef, { incarnation, generation: nextGen, deleted: false })
    }
    return { ok: true as const, data: chatData }
  })
}

/**
 * Stage a vault account's call recording and leave a pointer the client can list.
 * Requires a live conversation in the owner's catalog and a call ID that is safe
 * as an object name. Writes to object storage only.
 */
async function stageVaultRecording(uid: string, parsed: ParsedWebhook): Promise<void> {
  if (!isCallId(parsed.callId) || !(await vaultConversation(uid, parsed.chatId))) {
    console.error('[vapi/webhook] no vault conversation for recording', { chatId: parsed.chatId })
    return
  }
  const key = await stageRecording(uid, parsed.callId)
  if (!key) return
  await writeRecordingPointer(uid, {
    chatId: parsed.chatId,
    callId: parsed.callId,
    pendingRecordingKey: key,
    recordingDurationSeconds: parsed.durationSeconds,
    stagedAtMs: Date.now(),
  })
}

export async function webhookHandler(req: Request, res: Response, database = db): Promise<void> {
  // Vapi auth = a shared secret (NOT an HMAC of the body). The end-of-call-report
  // arrives with no custom headers, so accept ?secret= (always sent verbatim),
  // falling back to the secret headers.
  const provided = (req.query['secret']
    ?? req.headers['x-vapi-secret']
    ?? req.headers['x-vapi-signature']) as string | undefined
  if (provided !== config.VAPI_WEBHOOK_SECRET) {
    res.status(401).json({ error: 'Invalid signature' })
    return
  }

  const parsed = parseWebhookMessage(req.body)
  console.log('[vapi/webhook]', JSON.stringify({
    type: parsed.type, endedReason: parsed.endedReason,
    chatId: parsed.chatId, callId: parsed.callId,
    hasRecording: !!parsed.recordingUrl, transcriptLen: parsed.rawTranscript.length,
    // Duration is the ONLY way to read back Vapi's dashboard `maxDurationSeconds`
    // from our side: an `exceeded-max-duration` end reports the cap it hit. It was
    // previously written to Firestore but ONLY when recording staging succeeded,
    // so a staging failure (currently 400) also lost the duration.
    durationSeconds: parsed.durationSeconds,
  }))

  // Call ended → evict the in-RAM voice-call session so the DEK leaves memory
  // immediately (belt-and-suspenders with the TTL backstop). ADR-0087.
  if (parsed.type === 'end-of-call-report' && parsed.chatId) {
    evictByChatId(parsed.chatId)
  }

  // Zero-knowledge: the client persists the voice TRANSCRIPT itself from live events.
  // For the recording, the server can't encrypt (no DEK), so it only STAGES the
  // plaintext audio promptly (Vapi retains it ~14 days) and records a pointer; the
  // client encrypts + finalizes on next foreground. Best-effort — always ack so Vapi
  // does not retry.
  if (parsed.recordingUrl && parsed.chatId && parsed.callId) {
    try {
      // Vault account (owner claimed in the call metadata and confirmed by the
      // catalog): stage, then leave the pointer beside the staged audio. No
      // Firestore read or write. A claim the catalog does not confirm as a vault
      // account falls through to the chat document, which names the real owner.
      if (parsed.vaultUid && (await accountBackend(parsed.vaultUid)) === 'vault') {
        await stageVaultRecording(parsed.vaultUid, parsed)
      } else {
        const snap = await database.collection('chats').doc(parsed.chatId).get()
        const uid = snap.data()?.userId as string | undefined
        if (!uid) {
          console.error('[vapi/webhook] no chat/uid for recording', { chatId: parsed.chatId })
        } else if ((await accountBackend(uid)) === 'vault') {
          // The call began before the account moved to the vault (no owner in its
          // metadata). The old chat document only named the owner: nothing is
          // written to it.
          await stageVaultRecording(uid, parsed)
        } else {
          // recordingUrl only signals that a recording exists; it is not fetchable
          // (private storage), so staging downloads by callId instead.
          const key = await stageRecording(uid, parsed.callId)
          if (key) {
            const update: Record<string, unknown> = { pendingRecordingKey: key }
            if (parsed.durationSeconds != null) update.recordingDurationSeconds = parsed.durationSeconds
            await updateChatWithGraphRegistry(database, parsed.chatId, uid, update)
          }
        }
      }
    } catch (err) {
      console.error('[vapi/webhook] recording stage failed', err)
    }
  }

  res.json({ ok: true })
}

vapiRouter.post('/webhook', (req: Request, res: Response) => webhookHandler(req, res))

// ── recording-finalize (client re-uploaded the encrypted recording) ───────────

export async function recordingFinalizeHandler(req: Request, res: Response, database = db): Promise<void> {
  const uid = (req as any).uid as string
  const chatId = (req.body?.chatId as string | undefined) ?? ''
  const recordingPath = (req.body?.recordingPath as string | undefined) ?? ''
  if (!chatId || !recordingPath) { res.status(400).json({ error: 'chatId and recordingPath required' }); return }
  // The client may only point recordingPath at its own namespace.
  if (!recordingPath.startsWith(`users/${uid}/`)) { res.status(403).json({ error: 'forbidden' }); return }

  let backend: 'firestore' | 'vault'
  try {
    backend = await accountBackend(uid)
  } catch {
    // The account cannot be placed, so nothing is written to either store.
    res.status(503).json({ error: 'vault_unavailable' })
    return
  }
  if (backend === 'vault') {
    await finalizeVaultRecording(req, res, uid, chatId, recordingPath)
    return
  }

  const result = await updateChatWithGraphRegistry(database, chatId, uid, {
    recordingPath,
    pendingRecordingKey: admin.firestore.FieldValue.delete(),
  })
  if (!result.ok) { res.status(403).json({ error: 'forbidden' }); return }

  const stagingPath = result.data.pendingRecordingKey as string | undefined
  if (stagingPath) {
    try { await deleteStaging(stagingPath) } catch (err) { console.error('[vapi/recording-finalize] staging delete failed', err) }
  }
  res.json({ ok: true })
}

/**
 * Finalize for a vault account. The client has already uploaded the encrypted
 * recording and commits `recordingPath` to its own vault conversation record; the
 * server writes nothing to Firestore. It confirms the conversation in the catalog
 * and deletes the staged audio and its pointer.
 *
 * The call is named by `callId` (from GET /pending-recordings). Without one it is
 * taken from a `users/<uid>/voice/<callId>.wav` recording path.
 */
async function finalizeVaultRecording(
  req: Request, res: Response, uid: string, chatId: string, recordingPath: string,
): Promise<void> {
  let known: boolean
  try {
    known = (await vaultConversation(uid, chatId)) !== undefined
  } catch {
    res.status(503).json({ error: 'vault_unavailable' })
    return
  }
  if (!known) { res.status(403).json({ error: 'forbidden' }); return }

  const legacyPrefix = `users/${uid}/voice/`
  const fromPath = recordingPath.startsWith(legacyPrefix) && recordingPath.endsWith('.wav')
    ? recordingPath.slice(legacyPrefix.length, -4)
    : undefined
  const callId = req.body?.callId ?? fromPath
  if (!isCallId(callId)) { res.status(400).json({ error: 'callId required' }); return }

  try { await deleteRecordingPointer(uid, callId) } catch (err) {
    console.error('[vapi/recording-finalize] staging delete failed', err)
  }
  res.json({ ok: true, backend: 'vault', recordingPath })
}

/**
 * Pending call recordings of the caller, for accounts on the vault. A Firestore
 * account learns of a recording from `chats/{id}.pendingRecordingKey` and gets an
 * empty list here without any storage call.
 */
export async function pendingRecordingsHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    if ((await accountBackend(uid)) !== 'vault') { res.json({ recordings: [] }); return }
    res.set('Cache-Control', 'no-store').json({ recordings: await listRecordingPointers(uid) })
  } catch (err) {
    console.error('[vapi/pending-recordings] failed:', (err as any)?.name ?? 'Error')
    res.status(503).json({ error: 'vault_unavailable' })
  }
}

vapiRouter.get('/pending-recordings', firebaseAuth, (req: Request, res: Response) => pendingRecordingsHandler(req, res))

vapiRouter.post('/recording-finalize', firebaseAuth, (req: Request, res: Response) => recordingFinalizeHandler(req, res))
