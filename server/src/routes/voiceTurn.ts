import { withoutLibrary } from '../services/bookTool'
import { recordExchange } from '../personas/popularity'
import { runTurnTools, planPrivateSearch } from '../services/turnSearch'
import { promptDetails, promptReceiptWriter } from '../services/promptDetails'
import { vaultCatalog, accountBackend } from '../services/vault/accountBackend'
import { permitsHostedConversation, permitsTemporaryCompanion } from '../services/hostedConversation'
import { Router, Request, Response } from 'express'
import { z } from 'zod'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { requireAiConsent } from '../middleware/requireAiConsent'
import { creditsGate } from '../middleware/requireCredits'
import { chatCompletion, resolveProviders, resolveVoiceProvider } from '../services/aiClient'
import { usageContext } from '../services/usageLog'
import { hasAiSelection } from '../services/aiSelection'
import { aiCloneConversationMessages, conversationMessages, personaConversationMessages, PROMPTS } from '../services/prompts'
import { AI_CLONE_PERSONA_ID } from '../personas/schema'
import { applyShareFlags, loadAvailablePersona } from '../personas/turn'
import {
  CHALLENGE_PROBES,
  InterviewMarkerParser,
  LIFE_INTERVIEW_SCRIPT,
  SCENE_PROBES,
  findLifeInterviewSection,
} from '../services/lifeInterviewScript'

/**
 * One turn of a LOCAL voice call (on-device speech-to-text and text-to-speech).
 *
 * The phone hears the user, transcribes the utterance on device, builds every
 * piece of context on device (profile, today's entries, user memory, focal
 * entry, per-turn RAG over past entries) and posts it here as plaintext. This
 * route builds the voice prompt, streams the reply from the voice provider and
 * persists nothing. It never receives audio and never receives the user's key:
 * there is no `dek` field and no server-side decryption.
 *
 * POST /v1/ai/voice-turn
 * Returns: SSE, `data: {"delta":"..."}` chunks then `data: [DONE]`.
 *
 * With an `interview` field the turn belongs to a Life Story Interview sitting:
 * the interviewer prompt replaces the companion prompt, no journal context is
 * used, and the reply's leading tag is stripped and reported as
 * `data: {"interview":{"item":"B3","sectionComplete":false}}`.
 *
 * GET /v1/ai/voice-turn/interview-script returns the sections and questions.
 */

export const voiceTurnRouter = Router()

// A slow turn is dead air on a call.
const VOICE_FETCH_TIMEOUT_MS = 6_000
const VOICE_FETCH_ATTEMPTS = 2
const VOICE_FETCH_BACKOFF_MS = 150

// A new call has no persisted history. Never treat an existing, deleted,
// local-only or unverified conversation as a new call.
async function permitsLiveCall(uid: string, id: string): Promise<boolean> {
  if (!uid || !z.string().uuid().safeParse(id.slice(5)).success) return false
  try {
    if (await accountBackend(uid) !== 'vault') return false
    const catalog = await vaultCatalog()
    return !!catalog && (await catalog.getItems(uid, [id])).length === 0
  } catch { return false }
}

const BODY_SCHEMA = z.object({
  chatId: z.string().min(1),
  message: z.string().optional().default(''),
  webQuery: z.string().optional(),
  includePromptDetails: z.boolean().optional(),
  useConversationModel: z.boolean().optional(),
  isOpening: z.boolean().optional().default(false),
  history: z
    .array(z.object({ role: z.enum(['user', 'assistant']), content: z.string() }))
    .optional()
    .default([]),
  name: z.string().optional().default(''),
  bio: z.string().optional().default(''),
  profile: z.record(z.string(), z.string()).optional().default({}),
  todayContext: z.string().optional().default(''),
  ragContext: z.string().optional().default(''),
  aboutMe: z.array(z.string()).optional(),
  memoryContext: z.string().optional().default(''),
  recentThreads: z.string().optional().default(''),
  focalEntry: z.string().optional().default(''),
  now: z.string().optional().default(''),
  savedCompanionCall: z.boolean().optional(),
  personaId: z.string().min(1).max(80).optional(),
  shareMemories: z.boolean().optional(),
  shareJournal: z.boolean().optional(),
  shareBiography: z.boolean().optional(),
  interview: z
    .object({
      section: z.string().min(1).max(2),
      item: z.string().max(6).optional(),
      resumed: z.boolean().optional().default(false),
    })
    .optional(),
}).refine((data) => data.isOpening || data.message.length > 0, {
  message: 'message is required when isOpening is false',
}).refine((data) => data.personaId === undefined || (data.shareMemories !== undefined && data.shareJournal !== undefined && data.shareBiography !== undefined), {
  message: 'persona turns must state every sharing choice',
})

export async function voiceTurnHandler(req: Request, res: Response): Promise<void> {
  // Guard the whole handler: Express 4 does not forward async rejections.
  try {
    if (req.path === '/selected' && !hasAiSelection()) {
      res.status(400).json({ error: 'A saved provider or model is required' })
      return
    }
    const parsed = BODY_SCHEMA.safeParse(req.body)
    if (!parsed.success) {
      res.status(400).json({ error: 'Invalid voice turn body' })
      return
    }
    const body = parsed.data
    body.history = withoutLibrary(body.history)

    const uid = (req as any).uid
    // A saved iOS call retains its live UUID. Resuming it requires an owned
    // hosted record, even when the original device created it as a draft.
    const resume = body.savedCompanionCall === true && body.personaId !== undefined
    if ((body.chatId.startsWith('companion-') && !body.personaId) || (body.personaId && body.interview)) {
      res.status(400).json({ error: 'Invalid companion call' })
      return
    }
    const isAiClone = body.personaId === AI_CLONE_PERSONA_ID
    const allowedPromise = body.chatId.startsWith('temporary-companion-')
      ? permitsTemporaryCompanion(uid, body.chatId, body.personaId)
      : body.chatId.startsWith('live-') && !resume
        ? permitsLiveCall(uid, body.chatId)
        : permitsHostedConversation(uid, body.chatId)
    const personaPromise = body.personaId !== undefined && !isAiClone
      ? loadAvailablePersona(body.personaId)
      : Promise.resolve(undefined)
    const [allowed, loadedPersona] = await Promise.all([allowedPromise, personaPromise])
    if (!allowed) {
      res.status(403).json({ error: 'Hosted AI is unavailable for this conversation' })
      return
    }
    let shared: ReturnType<typeof applyShareFlags> | undefined
    let messages: { role: string; content: string }[]
    let markerParser: InterviewMarkerParser | null = null
    let validInterviewItems = new Set<string>()
    if (body.interview) {
      const section = findLifeInterviewSection(body.interview.section)
      if (!section) {
        res.status(400).json({ error: 'Unknown interview section' })
        return
      }
      validInterviewItems = new Set(section.items.map((item) => item.key))
      const known = section.items.some((i) => i.key === body.interview!.item)
      const systemPrompt = PROMPTS.lifeInterview({
        name: body.name,
        section,
        currentItem: known ? body.interview.item! : section.items[0].key,
        resumed: body.interview.resumed,
        sceneProbes: SCENE_PROBES,
        challengeProbes: CHALLENGE_PROBES,
        currentDateTime: body.now || undefined,
      })
      messages = [
        { role: 'system', content: systemPrompt },
        ...body.history,
        { role: 'user', content: body.isOpening && !body.message.trim() ? PROMPTS.interviewOpening : body.message },
      ]
      markerParser = new InterviewMarkerParser()
    } else if (isAiClone) {
      shared = applyShareFlags({
        name: body.name, bio: body.bio, profile: body.profile, journalContext: body.ragContext,
        focalEntry: body.focalEntry || undefined, todayContext: body.todayContext || undefined,
        memoryContext: body.memoryContext || undefined, recentThreads: body.recentThreads || undefined,
      }, body)
      messages = aiCloneConversationMessages(
        body.history, body.isOpening ? undefined : body.message,
        shared.name, shared.bio, shared.profile, shared.journalContext, shared.focalEntry,
        body.now || undefined, shared.todayContext, shared.memoryContext, shared.recentThreads, 'voice',
      )
    } else if (body.personaId !== undefined) {
      const persona = loadedPersona
      if (!persona) {
        res.status(404).json({ error: 'Persona not found' })
        return
      }
      const usage = usageContext.getStore()
      if (usage) {
        usage.feature = 'companion_voice'
        usage.personaId = persona.id
      }
      shared = applyShareFlags({
        name: body.name, bio: body.bio, profile: body.profile, journalContext: body.ragContext,
        focalEntry: body.focalEntry || undefined, todayContext: body.todayContext || undefined,
        memoryContext: body.memoryContext || undefined, recentThreads: body.recentThreads || undefined,
      }, body)
      messages = personaConversationMessages(
        persona.systemPrompt, body.history, body.isOpening ? undefined : body.message,
        shared.name, shared.bio, shared.profile, shared.journalContext, shared.focalEntry,
        body.now || undefined, shared.todayContext, shared.memoryContext, shared.recentThreads, persona.kind, 'voice',
      )
    } else {
      messages = conversationMessages(
        body.history, body.isOpening ? undefined : body.message,
        body.name,
        body.bio,
        body.profile,
        body.ragContext,
        body.focalEntry || undefined,
        body.now || undefined,
        body.todayContext || undefined,
        body.memoryContext || undefined,
        body.recentThreads || undefined,
        'voice', body.webQuery ? undefined : body.aboutMe,
      )
    }
    // Current clients use the same managed model as text. Released clients
    // without an explicit choice retain their latency-tuned voice default.
    const provider = body.useConversationModel || hasAiSelection() ? resolveProviders().primary : resolveVoiceProvider()
    let toolCalls
    const beginStream = () => {
      if (res.headersSent) return
      res.setHeader('X-Accel-Buffering', 'no')
      res.setHeader('Content-Type', 'text/event-stream')
      res.setHeader('Cache-Control', 'no-store')
      res.setHeader('Connection', 'keep-alive')
      res.flushHeaders()
    }
    if (!body.isOpening && !body.interview) {
      toolCalls = await runTurnTools(messages, body.message, body.webQuery, body.personaId !== undefined,
        'voice', (tool, active) => {
          beginStream()
          res.write(`data: ${JSON.stringify({ tool, active })}\n\n`)
        }, () => res.destroyed, provider, { uid, chatId: body.chatId, personaId: body.personaId })
      if (res.destroyed) return
      if (toolCalls && 'reply' in toolCalls) {
        res.write('data: ' + JSON.stringify({ delta: toolCalls.reply }) + '\n\n')
        res.end('data: [DONE]\n\n')
        return
      }
    }
    const started = Date.now()
    const aiRes = await chatCompletion(messages, {
      stream: true,
      fastVoice: true,
      provider,
      retry: {
        attempts: VOICE_FETCH_ATTEMPTS,
        timeoutMs: VOICE_FETCH_TIMEOUT_MS,
        baseBackoffMs: VOICE_FETCH_BACKOFF_MS,
      },
    })
    if (!aiRes.ok || !aiRes.body) {
      if (res.headersSent) {
        await aiRes.body?.cancel()
        throw new Error('Answer unavailable after tool execution')
      }
      const detail = await aiRes.text().catch(() => '<unreadable>')
      console.error(
        `[voice-turn] upstream FAILED provider=${provider.name} model=${provider.chatModel} ` +
          `status=${aiRes.status}`,
      )
      if (aiRes.status === 413 || (aiRes.status === 400 && /context_length|context window|maximum context|too many tokens/i.test(detail))) {
        res.status(413).json({ error: 'Full conversation exceeds model capacity' })
        return
      }
      res.status(502).json({ error: 'Voice model unavailable' })
      return
    }

    beginStream()
    const reportModel = body.includePromptDetails === true
      ? promptReceiptWriter(frame => res.write(frame), promptDetails(messages, body.interview ? undefined : shared ? {
        retrieved: shared.journalContext, memory: shared.memoryContext, focal: shared.focalEntry,
        today: shared.todayContext, threads: shared.recentThreads,
      } : {
        retrieved: body.ragContext, memory: body.memoryContext, focal: body.focalEntry,
        today: body.todayContext, threads: body.recentThreads,
      }, toolCalls), provider.chatModel)
      : undefined

    // SSE lines can split across read() chunks: buffer until a full line arrives.
    const decoder = new TextDecoder()
    const reader = (aiRes.body as any).getReader()
    let lineBuffer = ''
    let firstTokenMs = -1
    let chars = 0
    let personaReply = ''

    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      lineBuffer += decoder.decode(value as Uint8Array, { stream: true })
      const lines = lineBuffer.split('\n')
      lineBuffer = lines.pop() ?? ''
      for (const line of lines) {
        if (!line.startsWith('data: ')) continue
        const payload = line.slice(6).trim()
        if (payload === '[DONE]') continue
        try {
          const chunk = JSON.parse(payload) as { model?: unknown; choices?: Array<{ delta?: { content?: string } }> }
          reportModel?.(chunk.model)
          const raw = chunk.choices?.[0]?.delta?.content ?? ''
          if (!raw) continue
          if (firstTokenMs < 0) firstTokenMs = Date.now() - started
          let delta = raw
          if (markerParser) {
            const parsed = markerParser.feed(raw)
            if (parsed.marker && (parsed.marker.sectionComplete ||
                (parsed.marker.item !== null && validInterviewItems.has(parsed.marker.item)))) {
              res.write(`data: ${JSON.stringify({ interview: parsed.marker })}\n\n`)
            }
            delta = parsed.text
          }
          if (delta) {
            chars += delta.length
            if (body.personaId) personaReply += delta
            res.write(`data: ${JSON.stringify({ delta })}\n\n`)
          }
        } catch {}
      }
    }
    // A reply that ended while a possible tag was still being held back.
    const held = markerParser?.flush() ?? ''
    if (held) {
      chars += held.length
      res.write(`data: ${JSON.stringify({ delta: held })}\n\n`)
    }

    // Lengths and timings only: no transcript or journal content is logged.
    console.log(
      `[voice-turn] ok chat=${body.chatId.slice(0, 8)} provider=${provider.name} model=${provider.chatModel} ` +
        `firstTokenMs=${firstTokenMs} totalMs=${Date.now() - started} chars=${chars} ` +
        `history=${body.history.length} ragChars=${body.ragContext.length}` +
        (body.interview ? ` interview=${body.interview.section}` : ''),
    )
    reportModel?.()
    res.write('data: [DONE]\n\n')
    res.end()
    if (!body.isOpening) void recordExchange(body.personaId, uid, body.chatId, body.message, personaReply + held)
  } catch (err) {
    console.error('[voice-turn]', err)
    if (res.headersSent) {
      res.write(`data: ${JSON.stringify({ error: 'Stream failed' })}\n\n`)
      res.end()
    } else {
      res.status(500).json({ error: 'Voice turn failed' })
    }
  }
}

// Shared by regular text and voice turns, including calls not yet persisted.
voiceTurnRouter.post('/search-plan', firebaseAuth, creditsGate({ feature: 'search_plan' }), requireAiConsent, async (req, res) => {
  const parsed = z.object({
    chatId: z.string().min(1).max(200), message: z.string().trim().min(1).max(600),
  }).strict().safeParse(req.body)
  if (!parsed.success) { res.sendStatus(400); return }
  const { chatId, message } = parsed.data
  const uid = (req as any).uid
  res.setHeader('Cache-Control', 'no-store')
  try {
    if (chatId.startsWith('companion-') || !(chatId.startsWith('live-')
      ? await permitsLiveCall(uid, chatId) : await permitsHostedConversation(uid, chatId))) {
      res.sendStatus(403)
      return
    }
    res.json(await planPrivateSearch(message))
  } catch { res.json({ source: 'none' }) }
})

voiceTurnRouter.post('/', firebaseAuth, creditsGate({ feature: 'voice_turn' }), requireAiConsent, voiceTurnHandler)
// Clients with a saved override use this route so older servers cannot silently ignore it.
voiceTurnRouter.post('/selected', firebaseAuth, creditsGate({ feature: 'voice_turn' }), requireAiConsent, voiceTurnHandler)
voiceTurnRouter.post('/full', firebaseAuth, creditsGate({ feature: 'voice_turn' }), requireAiConsent, voiceTurnHandler)

/** The interview's sections and questions. Static, no user data. */
voiceTurnRouter.get('/interview-script', firebaseAuth, (_req: Request, res: Response) => {
  res.json(LIFE_INTERVIEW_SCRIPT)
})
