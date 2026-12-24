import { _setVaultCatalogForTests } from '../services/vault/accountBackend'
import { vaultStoreWith } from '../services/vault/vaultFixture'
import { afterEach, describe, it, expect, vi, beforeEach } from 'vitest'

const chatCompletion = vi.fn()

vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: function firebaseAuth(req: any, _res: any, next: any) { req.uid = 'u'; next() },
  db: { collection: () => ({ doc: () => ({}) }), getAll: async () => [{ data: () => ({ userId: 'u' }) }] },
}))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: function requireAiConsent(_r: any, _res: any, next: any) { next() } }))
vi.mock('../config', () => ({ config: {}, enforceAiConsentEnabled: () => false }))
vi.mock('../services/aiClient', () => ({
  chatCompletion: (...args: any[]) => chatCompletion(...args),
  activeChatModel: () => 'text-model',
  resolveVoiceProvider: () => ({ name: 'venice', chatModel: 'voice-model' }),
}))

import { voiceTurnRouter, voiceTurnHandler } from './voiceTurn'
import { chatHandler } from './chat'
import { CONVERSATION_INSTRUCTION } from '../services/prompts'

/** A streaming upstream reply made of OpenAI-style SSE chunks. */
function streamReply(deltas: string[], model?: string) {
  const encoder = new TextEncoder()
  const frames = deltas.map(d => `data: ${JSON.stringify({ model, choices: [{ delta: { content: d } }] })}\n\n`)
  frames.push('data: [DONE]\n\n')
  let i = 0
  return {
    ok: true,
    status: 200,
    body: {
      getReader: () => ({
        read: async () =>
          i < frames.length ? { done: false, value: encoder.encode(frames[i++]) } : { done: true, value: undefined },
      }),
    },
  }
}

function mockRes() {
  const res: any = { statusCode: 200, headersSent: false, written: [] as string[] }
  res.status = vi.fn((c: number) => { res.statusCode = c; return res })
  res.json = vi.fn((b: any) => { res.body = b; return res })
  res.setHeader = vi.fn()
  res.flushHeaders = vi.fn(() => { res.headersSent = true })
  res.write = vi.fn((s: string) => { res.written.push(s); return true })
  res.end = vi.fn()
  return res
}

function body(over: Record<string, any> = {}) {
  return {
    chatId: 'chat-12345678',
    message: 'What did I write about the launch?',
    history: [
      { role: 'assistant', content: 'Hi, Konrad.' },
      { role: 'user', content: 'Hey.' },
    ],
    name: 'Konrad',
    bio: 'A builder.',
    profile: { goals: 'ship it', preferredName: 'Konrad' },
    todayContext: 'TODAY-ENTRY',
    ragContext: 'PAST-ENTRY',
    memoryContext: 'MEMORY-LADDER',
    focalEntry: 'FOCAL-ENTRY',
    now: '2026-11-15 10:00 JST',
    ...over,
  }
}

beforeEach(() => { chatCompletion.mockReset() })

describe('voiceTurn route', () => {
  it('is mounted behind auth, the credits gate and AI consent', () => {
    const layer = (voiceTurnRouter as any).stack.find((l: any) => l.route?.path === '/' && l.route?.methods?.post)
    expect(layer).toBeTruthy()
    const names = layer.route.stack.map((s: any) => s.name)
    expect(names).toEqual(['firebaseAuth', 'requireCredits', 'requireAiConsent', 'voiceTurnHandler'])
  })

  it.each([true, false])('streams a profile-based clone reply with opening=%s', async isOpening => {
    chatCompletion.mockResolvedValue(streamReply(['Hello.']))
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body({
      personaId: 'ai-clone', isOpening, shareBiography: true, shareMemories: true, shareJournal: false,
    }) } as any, res)
    expect(res.statusCode).toBe(200)
    expect(res.written.join('')).toContain('Hello.')
    const messages = chatCompletion.mock.calls[0][0]
    expect(messages[0].content).toContain('personal AI clone')
    expect(messages[0].content).toContain('A builder.')
    expect(messages[0].content).toContain('MEMORY-LADDER')
    expect(JSON.stringify(messages)).not.toMatch(/TODAY-ENTRY|PAST-ENTRY|FOCAL-ENTRY/)
    if (!isOpening) expect(messages.at(-1).content).toBe(body().message)
  })

  it('respects disabled profile and memory sharing for a clone call', async () => {
    chatCompletion.mockResolvedValue(streamReply(['Hello.']))
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body({
      personaId: 'ai-clone', isOpening: true, shareBiography: false, shareMemories: false, shareJournal: false,
    }) } as any, res)
    expect(res.statusCode).toBe(200)
    expect(JSON.stringify(chatCompletion.mock.calls[0][0])).not.toMatch(/A builder|ship it|MEMORY-LADDER/)
  })

  it('streams deltas as SSE and ends with [DONE]', async () => {
    chatCompletion.mockResolvedValue(streamReply(['Hello ', 'there.']))
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body() } as any, res)

    expect(res.written).toEqual([
      'data: {"delta":"Hello "}\n\n',
      'data: {"delta":"there."}\n\n',
      'data: [DONE]\n\n',
    ])
    expect(res.end).toHaveBeenCalled()
  })

  it.each([voiceTurnHandler, chatHandler])('returns the exact provider input when requested', async handler => {
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    const res = mockRes()
    await handler({ uid: 'u', body: body({ includePromptDetails: true, journalContext: 'PAST-ENTRY' }) } as any, res)
    const details = JSON.parse(res.written[0].slice(6)).promptDetails
    const [messages] = chatCompletion.mock.calls[0]
    expect(details.textModelID).toBe(handler === chatHandler ? 'text-model' : 'voice-model')
    expect(details.requestedTextModelID).toBe(details.textModelID)
    expect(details.reportedTextModelID).toBeUndefined()
    expect(details.systemPrompt).toBe(messages[0].content)
    expect(details.messages).toEqual(messages.slice(1))
    expect(details.context.map((s: { content: string }) => s.content)).toEqual([
      'PAST-ENTRY', 'MEMORY-LADDER', 'FOCAL-ENTRY', 'TODAY-ENTRY',
    ])
  })

  it.each([voiceTurnHandler, chatHandler])('records the upstream model when a provider resolves a model alias', async handler => {
    chatCompletion.mockResolvedValue(streamReply(['ok'], 'resolved-2026-12'))
    const res = mockRes()
    await handler({ uid: 'u', body: body({ includePromptDetails: true }) } as any, res)
    expect(JSON.parse(res.written[0].slice(6)).promptDetails).toMatchObject({
      requestedTextModelID: handler === chatHandler ? 'text-model' : 'voice-model',
      textModelID: 'resolved-2026-12', reportedTextModelID: 'resolved-2026-12',
    })
  })

  it('keeps journal context out of interview receipts', async () => {
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body({ includePromptDetails: true, interview: { section: 'A' } }) } as any, res)
    const details = JSON.parse(res.written[0].slice(6)).promptDetails
    expect(details.context).toEqual([])
    expect(details.systemPrompt).not.toContain('MEMORY-LADDER')
  })

  it.each([voiceTurnHandler, chatHandler])('adds the short-reply line only when the app asks for it', async handler => {
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    await handler({ uid: 'u', body: body({ shortReplies: true }) } as any, mockRes())
    expect(chatCompletion.mock.calls[0][0][0].content).toContain('Keep every reply short')
    chatCompletion.mockClear()
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    await handler({ uid: 'u', body: body() } as any, mockRes())
    expect(chatCompletion.mock.calls[0][0][0].content).not.toContain('Keep every reply short')
  })

  it('builds the voice prompt from client context and uses the voice provider', async () => {
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    await voiceTurnHandler({ uid: 'u', body: body() } as any, mockRes())

    const [messages, opts] = chatCompletion.mock.calls[0]
    expect(messages[0].role).toBe('system')
    expect(messages[0].content).toContain('Preferred name: Konrad')
    for (const marker of ['TODAY-ENTRY', 'PAST-ENTRY', 'MEMORY-LADDER', 'FOCAL-ENTRY', '2026-11-15 10:00 JST']) {
      expect(messages[0].content).toContain(marker)
    }
    expect(messages.slice(2)).toEqual([
      { role: 'assistant', content: 'Hi, Konrad.' },
      { role: 'user', content: 'Hey.' },
      { role: 'user', content: 'What did I write about the launch?' },
    ])
    expect(opts.stream).toBe(true)
    expect(opts.provider).toEqual({ name: 'venice', chatModel: 'voice-model' })
    expect(opts.retry.timeoutMs).toBeLessThanOrEqual(6_000)
  })

  it('ignores a dek field: the route never takes the user key', async () => {
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    await voiceTurnHandler({ uid: 'u', body: body({ dek: 'c2VjcmV0LWtleQ==' }) } as any, mockRes())
    expect(JSON.stringify(chatCompletion.mock.calls[0])).not.toContain('c2VjcmV0LWtleQ==')
  })

  it('rejects a body without a message', async () => {
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body({ message: '' }) } as any, res)
    expect(res.statusCode).toBe(400)
    expect(chatCompletion).not.toHaveBeenCalled()
  })

  it('allows an empty message when isOpening is true and injects opening prompt + trigger', async () => {
    chatCompletion.mockResolvedValue(streamReply(['Hey Konrad, ', 'how did the launch go?']))
    const res = mockRes()
    await voiceTurnHandler({
      uid: 'u', body: body({ message: '', history: [], isOpening: true, recentThreads: '- 2026-12-01: launch prep' }),
    } as any, res)

    expect(res.statusCode).toBe(200)
    const [messages] = chatCompletion.mock.calls[0]
    expect(messages[0].content).toContain(CONVERSATION_INSTRUCTION)
    expect(messages[0].content).toContain('- 2026-12-01: launch prep')
    expect(messages[1].role).toBe('user')
    expect(messages[1].content).toContain('opening question')
    expect(res.written.join('')).toContain('Hey Konrad, ')
  })

  it.each([true, false])('adds spoken delivery only to the voice system prompt (opening=%s)', async opening => {
    const voice = body({ isOpening: opening, ...(opening ? { history: [], message: '' } : {}) })
    chatCompletion.mockImplementation(() => streamReply(['answer']))
    await voiceTurnHandler({ uid: 'u', body: voice } as any, mockRes())
    const voiceMessages = chatCompletion.mock.calls[0][0]
    await chatHandler({ uid: 'u', body: {
      ...voice, opening, message: opening ? undefined : voice.message, journalContext: voice.ragContext,
    } } as any, mockRes())
    const textMessages = chatCompletion.mock.calls[1][0]
    expect(textMessages[0].content).toContain(CONVERSATION_INSTRUCTION)
    expect(voiceMessages[0].content).toContain(CONVERSATION_INSTRUCTION)
    expect(voiceMessages[0].content).toContain('live spoken conversation')
    expect(textMessages[0].content).not.toContain('live spoken conversation')
    expect(textMessages.slice(1)).toEqual(voiceMessages.slice(1))
    expect(textMessages[0].content).toContain('Preferred name: Konrad')
    expect(textMessages[0].content).not.toContain('"preferredName"')
    expect(textMessages[1].content.includes('opening question')).toBe(opening)
  })

  it('returns 502 when the voice model is unavailable, before any stream starts', async () => {
    chatCompletion.mockResolvedValue({ ok: false, status: 503, body: null, text: async () => 'busy' })
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body() } as any, res)
    expect(res.statusCode).toBe(502)
    expect(res.written).toEqual([])
  })

  it('sends all 55 text-chat turns with their roles and repeated words', async () => {
    const history = Array.from({ length: 55 }, (_, i) => ({
      role: i % 3 === 0 ? 'assistant' : 'user', content: i % 6 === 0 ? 'same words' : String(i),
    }))
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    await chatHandler({ uid: 'u', body: body({ history, message: 'same words' }) } as any, mockRes())
    expect(chatCompletion.mock.calls[0][0].slice(2)).toEqual([...history, { role: 'user', content: 'same words' }])
  })

  it('reports full-history capacity errors without sending a shortened retry', async () => {
    chatCompletion.mockResolvedValue({ ok: false, status: 400, body: null, text: async () => 'context_length_exceeded' })
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body() } as any, res)
    expect(res.statusCode).toBe(413)
    expect(chatCompletion).toHaveBeenCalledTimes(1)
  })

  it('returns 500 when the provider call throws', async () => {
    chatCompletion.mockRejectedValue(new Error('timeout'))
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body() } as any, res)
    expect(res.statusCode).toBe(500)
  })
})

describe('complete voice history', () => {
  it.each([undefined, { section: 'B', item: 'B1', resumed: true }])('preserves every prior turn including consecutive user turns', async interview => {
    const history = Array.from({ length: 55 }, (_, i) => ({
      role: i % 3 === 0 ? 'assistant' : 'user', content: i % 5 === 0 ? 'again' : String(i),
    }))
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    await voiceTurnHandler({ uid: 'u', body: body({ history, interview, message: 'current' }) } as any, mockRes())
    expect(chatCompletion.mock.calls[0][0].slice(interview ? 1 : 2)).toEqual([...history, { role: 'user', content: 'current' }])
  })
})

describe('voiceTurn route, life interview', () => {
  it('ignores progress tags outside the current section while still speaking the reply', async () => {
    chatCompletion.mockResolvedValue(streamReply(['[#C1] Tell me more.']))
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body({ interview: { section: 'B', item: 'B2' } }) } as any, res)
    expect(res.written.join('')).not.toContain('"interview"')
    expect(res.written.join('')).toContain('Tell me more.')
  })

  it('uses the interviewer prompt and no journal context', async () => {
    chatCompletion.mockResolvedValue(streamReply(['[#B2] ', 'What changed?']))
    await voiceTurnHandler(
      { uid: 'u', body: body({ interview: { section: 'B', item: 'B2', resumed: true } }) } as any,
      mockRes(),
    )

    const system = chatCompletion.mock.calls[0][0][0].content as string
    expect(system).toContain('life story interview')
    expect(system).toContain('B2 (Turning point)')
    expect(system).toContain('the current question is B2')
    expect(system).toContain('coming back')
    for (const leaked of ['TODAY-ENTRY', 'PAST-ENTRY', 'MEMORY-LADDER', 'FOCAL-ENTRY', 'A builder.']) {
      expect(system).not.toContain(leaked)
    }
  })

  it('strips the leading tag from speech and reports it as an interview event', async () => {
    chatCompletion.mockResolvedValue(streamReply(['[#', 'B3', '] Thank you. ', 'A happy early memory?']))
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body({ interview: { section: 'B', item: 'B2' } }) } as any, res)

    expect(res.written).toEqual([
      'data: {"interview":{"item":"B3","sectionComplete":false}}\n\n',
      'data: {"delta":"Thank you. "}\n\n',
      'data: {"delta":"A happy early memory?"}\n\n',
      'data: [DONE]\n\n',
    ])
  })

  it('reports the end of the section', async () => {
    chatCompletion.mockResolvedValue(streamReply(['[#DONE] That is the end of this part.']))
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body({ interview: { section: 'G', item: 'G2' } }) } as any, res)
    expect(res.written[0]).toBe('data: {"interview":{"item":null,"sectionComplete":true}}\n\n')
    expect(res.written[1]).toBe('data: {"delta":"That is the end of this part."}\n\n')
  })

  it('speaks an untagged reply unchanged', async () => {
    chatCompletion.mockResolvedValue(streamReply(['Take ', 'your time.']))
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body({ interview: { section: 'A' } }) } as any, res)
    expect(res.written).toEqual([
      'data: {"delta":"Take "}\n\n',
      'data: {"delta":"your time."}\n\n',
      'data: [DONE]\n\n',
    ])
  })

  it('falls back to the first question when the item is unknown', async () => {
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    await voiceTurnHandler({ uid: 'u', body: body({ interview: { section: 'D', item: 'Z9' } }) } as any, mockRes())
    expect(chatCompletion.mock.calls[0][0][0].content).toContain('the current question is D1')
  })

  it('rejects an unknown section', async () => {
    const res = mockRes()
    await voiceTurnHandler({ uid: 'u', body: body({ interview: { section: 'X' } }) } as any, res)
    expect(res.statusCode).toBe(400)
    expect(chatCompletion).not.toHaveBeenCalled()
  })

  it('serves the script behind auth', () => {
    const layer = (voiceTurnRouter as any).stack.find(
      (l: any) => l.route?.path === '/interview-script' && l.route?.methods?.get,
    )
    expect(layer).toBeTruthy()
    expect(layer.route.stack[0].name).toBe('firebaseAuth')
    const res = mockRes()
    layer.route.stack[1].handle({} as any, res)
    expect(res.body.sections.map((s: any) => s.key)).toEqual(['A', 'B', 'C', 'D', 'E', 'F', 'G'])
  })
})

it('allows a fresh hosted vault call only while its ID is unused', async () => {
  const { _setVaultCatalogForTests } = await import('../services/vault/accountBackend.js')
  const getItems = vi.fn().mockResolvedValueOnce([]).mockResolvedValueOnce([{ flags: { localModel: true } }])
    .mockResolvedValueOnce([{ deleted: true }]).mockRejectedValueOnce(new Error('offline'))
  _setVaultCatalogForTests(() => ({ getAccount: async () => ({ backend: 'vault' }), getItems } as any))
  try {
    chatCompletion.mockResolvedValue(streamReply(['ok']))
    for (const status of [200, 403, 403, 403]) {
      const res = mockRes()
      await voiceTurnHandler({ uid: 'u', body: body({ chatId: 'live-105b1612-a173-4a43-ba4c-b30b640263ff' }) } as any, res)
      expect(res.statusCode).toBe(status)
    }
    expect(chatCompletion).toHaveBeenCalledTimes(1)
  } finally { _setVaultCatalogForTests(undefined) }
})

beforeEach(async () => {
  const store = await vaultStoreWith('u', [{ itemId: 'chat-12345678' }])
  _setVaultCatalogForTests(() => store)
})
afterEach(() => _setVaultCatalogForTests())
