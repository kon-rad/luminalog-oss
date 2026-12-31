import { withoutLibrary } from '../services/bookTool'
import { recordExchange } from '../personas/popularity'
import { runTurnTools } from '../services/turnSearch'
import { promptDetails, promptReceiptWriter } from '../services/promptDetails'
import { permitsHostedConversation, permitsTemporaryCompanion } from '../services/hostedConversation'
import { Router, Request, Response } from 'express'
import { firebaseAuth, db } from '../middleware/firebaseAuth'
import { requireAiConsent } from '../middleware/requireAiConsent'
import { creditsGate } from '../middleware/requireCredits'
import { activeChatModel, chatCompletion } from '../services/aiClient'
import { usageContext } from '../services/usageLog'
import { aiCloneConversationMessages, conversationMessages, personaConversationMessages } from '../services/prompts'
import { AI_CLONE_PERSONA_ID } from '../personas/schema'
import { applyShareFlags, loadAvailablePersona } from '../personas/turn'
import type { ProfileFields } from '../services/profileContext'

export const chatRouter = Router()

export async function chatHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const { chatId, message, opening = false } = req.body ?? {}

  if (typeof chatId !== 'string' || !chatId || typeof opening !== 'boolean' ||
      (opening ? message !== undefined : typeof message !== 'string' || !message.trim())) {
    res.status(400).json({ error: 'Invalid chat turn' })
    return
  }

  // The ENTIRE handler is guarded: Express 4 does not forward async-handler
  // rejections, so an unguarded throw before the response begins sends NOTHING
  // (the client hangs to its own timeout) and crashes the process under Node's
  // default unhandledRejection behaviour. Always send a terminal response.
  try {
    const body = req.body as {
      bio?: string; name?: string; profile?: ProfileFields
      includePromptDetails?: boolean
      webQuery?: unknown
      history?: Array<{ role?: string; content?: string }>
      journalContext?: string; focalEntry?: string
      now?: string; todayContext?: string; aboutMe?: string[]; memoryContext?: string; recentThreads?: string
      personaId?: unknown; shareMemories?: unknown; shareJournal?: unknown; shareBiography?: unknown
    }

    // Zero-knowledge: the client sends every piece of context as PLAINTEXT (bio,
    // profile, chat history, the client-side RAG `journalContext`, and any focal
    // entry). The server NEVER decrypts: it builds the prompt and streams the reply;
    // the client persists + re-encrypts the messages itself.
    if (!Array.isArray(body.history) || body.history.some(m => !m || !['user', 'assistant'].includes(m.role ?? '') || typeof m.content !== 'string') || (opening && body.history.length !== 0)) {
      res.status(400).json({ error: 'Missing client context (history)' })
      return
    }
    if (chatId.startsWith('companion-') && body.personaId === undefined) {
      res.status(400).json({ error: 'Missing companion' })
      return
    }
    const allowed = chatId.startsWith('temporary-companion-')
      ? await permitsTemporaryCompanion(uid, chatId, body.personaId)
      : await permitsHostedConversation(uid, chatId)
    if (!allowed) {
      res.status(403).json({ error: 'Hosted AI is unavailable for this conversation' })
      return
    }
    let name = body.name ?? ''
    let bio = body.bio ?? ''
    let profile: ProfileFields = body.profile ?? {}
    const history = withoutLibrary(body.history.map(m => ({
      role: String(m.role ?? 'user'),
      content: String(m.content ?? ''),
    })))
    let journalContext = body.journalContext ?? ''
    let focalEntry = body.focalEntry || undefined
    const now = body.now || undefined
    let todayContext = body.todayContext || undefined
    let memoryContext = body.memoryContext || undefined
    let recentThreads = body.recentThreads || undefined

    let messages
    if (body.personaId === undefined) {
      messages = conversationMessages(history, opening ? undefined : message,
        name, bio, profile, journalContext, focalEntry, now, todayContext, memoryContext, recentThreads,
        'chat', body.webQuery ? undefined : body.aboutMe,
      )
    } else if (body.personaId === AI_CLONE_PERSONA_ID) {
      if (![body.shareMemories, body.shareJournal, body.shareBiography].every(f => typeof f === 'boolean')) {
        res.status(400).json({ error: 'Persona turns must state every sharing choice' })
        return
      }
      // The AI clone's system prompt is built directly from the user's profile;
      // journal entries and prior threads still obey shareJournal / shareMemories.
      const shared = applyShareFlags({ name, bio, profile, journalContext, focalEntry, todayContext, memoryContext, recentThreads }, {
        shareMemories: body.shareMemories as boolean | undefined,
        shareJournal: body.shareJournal as boolean | undefined,
        shareBiography: true,
      })
      ;({ journalContext, focalEntry, todayContext, memoryContext, recentThreads } = shared)
      messages = aiCloneConversationMessages(
        history, opening ? undefined : message,
        shared.name, shared.bio, shared.profile, shared.journalContext, shared.focalEntry,
        now, shared.todayContext, shared.memoryContext, shared.recentThreads, 'chat',
      )
    } else {
      // Persona turn. Unknown, hidden or held-for-review personas look the same: 404.
      if (![body.shareMemories, body.shareJournal, body.shareBiography].every(f => typeof f === 'boolean')) {
        res.status(400).json({ error: 'Persona turns must state every sharing choice' })
        return
      }
      const persona = await loadAvailablePersona(body.personaId)
      if (!persona) {
        res.status(404).json({ error: 'Persona not found' })
        return
      }
      const usage = usageContext.getStore()
      if (usage) {
        usage.feature = 'companion_chat'
        usage.personaId = persona.id
      }
      const shared = applyShareFlags({ name, bio, profile, journalContext, focalEntry, todayContext, memoryContext, recentThreads }, {
        shareMemories: body.shareMemories as boolean | undefined,
        shareJournal: body.shareJournal as boolean | undefined,
        shareBiography: body.shareBiography as boolean | undefined,
      })
      ;({ name, bio, profile, journalContext, focalEntry, memoryContext, recentThreads } = shared)
      todayContext = shared.todayContext
      messages = personaConversationMessages(persona.systemPrompt, history, opening ? undefined : message,
        name, bio, profile, journalContext, focalEntry, now, todayContext, memoryContext, recentThreads, persona.kind, 'chat',
      )
    }

    let toolCalls
    const beginStream = () => {
      if (res.headersSent) return
      res.setHeader('X-Accel-Buffering', 'no')
      res.setHeader('Content-Type', 'text/event-stream')
      res.setHeader('Cache-Control', 'no-store')
      res.setHeader('Connection', 'keep-alive')
      res.flushHeaders()
    }
    if (!opening) {
      toolCalls = await runTurnTools(messages, message, body.webQuery, body.personaId !== undefined,
        'chat', (tool, active) => {
          beginStream()
          res.write(`data: ${JSON.stringify({ tool, active })}\n\n`)
        }, () => res.destroyed, undefined, { uid, chatId, personaId: body.personaId })
      if (res.destroyed) return
      if (toolCalls && 'reply' in toolCalls) {
        res.write('data: ' + JSON.stringify({ delta: toolCalls.reply }) + '\n\n')
        res.end('data: [DONE]\n\n')
        return
      }
    }
    const aiRes = await chatCompletion(messages, { stream: true })
    if (!aiRes.ok || !aiRes.body) {
      if (res.headersSent) {
        await aiRes.body?.cancel()
        throw new Error('Answer unavailable after tool execution')
      }
      const detail = await aiRes.text().catch(() => '')
      if (aiRes.status === 413 || (aiRes.status === 400 && /context_length|context window|maximum context|too many tokens/i.test(detail))) {
        res.status(413).json({ error: 'Full conversation exceeds model capacity' })
        return
      }
      throw new Error(`Chat model unavailable: ${aiRes.status}`)
    }

    beginStream()
    const reportModel = body.includePromptDetails === true
      ? promptReceiptWriter(frame => res.write(frame), promptDetails(messages, {
        retrieved: journalContext, memory: memoryContext, focal: focalEntry, today: todayContext, threads: recentThreads,
      }, toolCalls), activeChatModel())
      : undefined

    let fullReply = ''
    // SSE lines can be split across read() chunks, so we buffer incomplete lines
    // and only process them once a full newline-terminated line arrives.
    const decoder = new TextDecoder()
    const reader = (aiRes.body as any).getReader()
    let lineBuffer = ''

    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      lineBuffer += decoder.decode(value as Uint8Array, { stream: true })
      const lines = lineBuffer.split('\n')
      // Keep the last element: it may be an incomplete line awaiting more data.
      lineBuffer = lines.pop() ?? ''
      for (const line of lines) {
        if (!line.startsWith('data: ')) continue
        const raw = line.slice(6).trim()
        if (raw === '[DONE]') continue
        try {
          const parsed = JSON.parse(raw) as { model?: unknown; choices?: Array<{ delta?: { content?: string } }> }
          reportModel?.(parsed.model)
          const delta = parsed.choices?.[0]?.delta?.content ?? ''
          if (delta) {
            fullReply += delta
            res.write(`data: ${JSON.stringify({ delta })}\n\n`)
          }
        } catch {}
      }
    }

    // The client persists + re-encrypts both the user message and this reply itself
    // (zero-knowledge: the server holds no DEK), so nothing is written here.
    reportModel?.()
    res.write('data: [DONE]\n\n')
    res.end()
    if (!opening) void recordExchange(body.personaId, uid, chatId, message, fullReply)
  } catch (err) {
    console.error('[chat]', err)
    // If streaming already started, surface the error in-band; otherwise the
    // headers are still open, so reply with a normal JSON 500.
    if (res.headersSent) {
      res.write(`data: ${JSON.stringify({ error: 'Stream failed' })}\n\n`)
      res.end()
    } else {
      res.status(500).json({ error: 'Chat failed' })
    }
  }
}

chatRouter.post('/', firebaseAuth, creditsGate({ feature: 'chat' }), requireAiConsent, chatHandler)
