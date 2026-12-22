import { describe, it, expect, vi, beforeEach } from 'vitest'

const { store, permits, completion } = vi.hoisted(() => ({
  store: new Map<string, any>(),
  permits: vi.fn(),
  completion: vi.fn(),
}))
vi.mock('../middleware/firebaseAuth', () => ({ firebaseAuth: vi.fn(), db: {} }))
vi.mock('../middleware/requirePro', () => ({ requirePro: vi.fn() }))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: vi.fn() }))
vi.mock('../services/aiClient', () => ({
  chatCompletion: completion,
  activeChatModel: () => 'm',
  hasAiSelection: () => false,
  resolveProviders: () => ({ primary: { name: 'p', chatModel: 'm' } }),
  resolveVoiceProvider: () => ({ name: 'p', chatModel: 'm' }),
}))
vi.mock('../services/hostedConversation', () => ({
  permitsHostedConversation: permits,
  permitsTemporaryCompanion: vi.fn(async () => true),
}))
vi.mock('./store', () => ({
  getAvailablePersonaFromDb: async (id: string) => {
    const p = store.get(id)
    return p && p.visible === true && p.reviewRequired !== true ? p : undefined
  },
}))

import { applyShareFlags, loadAvailablePersona } from './turn'
import { AI_CLONE_PERSONA_ID, personaChatsCollection } from './schema'
import { chatHandler } from '../routes/chat'

const ctx = {
  name: 'Sam', bio: 'BIO', profile: { occupation: 'x' } as any, journalContext: 'RAG', focalEntry: 'FOCAL',
  todayContext: 'TODAY', memoryContext: 'MEM', recentThreads: 'THREADS',
}

describe('applyShareFlags', () => {
  it('keeps everything by default', () => expect(applyShareFlags(ctx, {})).toEqual(ctx))
  it('journal off drops retrieved, linked and today journal text, and nothing else', () => {
    const out = applyShareFlags(ctx, { shareJournal: false })
    expect(out).toMatchObject({ journalContext: '', focalEntry: undefined, todayContext: undefined, memoryContext: 'MEM', recentThreads: 'THREADS', bio: 'BIO' })
  })
  it('memories off drops memories and threads only', () => {
    expect(applyShareFlags(ctx, { shareMemories: false })).toMatchObject({ memoryContext: undefined, recentThreads: undefined, journalContext: 'RAG', todayContext: 'TODAY' })
  })
  it('biography off drops name, bio and profile only', () => {
    expect(applyShareFlags(ctx, { shareBiography: false })).toMatchObject({ name: '', bio: '', profile: {}, journalContext: 'RAG' })
  })
})

describe('persona chat ownership and prompt', () => {
  beforeEach(() => {
    store.clear(); permits.mockReset().mockResolvedValue(true); completion.mockReset()
    vi.spyOn(console, 'error').mockImplementation(() => {})
    store.set('p1', { id: 'p1', visible: true, reviewRequired: false, ageGate: false, systemPrompt: 'PERSONA_PROMPT '.repeat(20) })
  })
  const run = async (body: any) => {
    const r: any = { status: vi.fn((c: number) => { r.code = c; return r }), json: vi.fn(), setHeader: vi.fn(), flushHeaders: vi.fn(), write: vi.fn(), end: vi.fn() }
    await chatHandler({ uid: 'u', body } as any, r)
    return r
  }
  it('checks ownership in the persona chats collection, not chats', async () => {
    completion.mockResolvedValue({ ok: false, status: 500, text: async () => '' })
    await run({ chatId: 'c1', personaId: 'p1', message: 'hi', history: [], shareMemories: true, shareJournal: true, shareBiography: true })
    expect(permits).toHaveBeenCalledWith('u', 'c1', personaChatsCollection())
  })
  it('checks the chats collection for a normal chat', async () => {
    completion.mockResolvedValue({ ok: false, status: 500, text: async () => '' })
    await run({ chatId: 'c1', message: 'hi', history: [] })
    expect(permits).toHaveBeenCalledWith('u', 'c1', 'chats')
  })
  it('does not send today journal text when journal sharing is off', async () => {
    completion.mockResolvedValue({ ok: false, status: 500, text: async () => '' })
    await run({ chatId: 'c1', personaId: 'p1', message: 'hi', history: [], todayContext: 'TODAY_SECRET', shareMemories: true, shareJournal: false, shareBiography: true })
    expect(JSON.stringify(completion.mock.calls[0][0])).not.toContain('TODAY_SECRET')
  })
  it('a persona chat id owned only in chats is refused', async () => {
    permits.mockResolvedValue(false)
    const r = await run({ chatId: 'c1', personaId: 'p1', message: 'hi', history: [], shareMemories: true, shareJournal: true, shareBiography: true })
    expect(r.code).toBe(403)
  })
  it('ai-clone builds its system prompt directly from the user profile without DB lookup', async () => {
    completion.mockResolvedValue({ ok: false, status: 500, text: async () => '' })
    await run({
      chatId: 'companion-1',
      personaId: AI_CLONE_PERSONA_ID,
      message: 'What should I focus on?',
      history: [],
      name: 'Konrad',
      bio: 'Builder and runner.',
      profile: { work: 'Argo', goals: 'Ship fast' },
      memoryContext: 'Likes ocean swims.',
      todayContext: 'TODAY_SECRET',
      shareMemories: true,
      shareJournal: false,
      shareBiography: true,
    })
    const systemPrompt = completion.mock.calls[0][0][0].content as string
    expect(systemPrompt).toContain('personal AI clone')
    expect(systemPrompt).toContain('Konrad')
    expect(systemPrompt).toContain('Builder and runner.')
    expect(systemPrompt).toContain('Ship fast')
    expect(systemPrompt).toContain('Likes ocean swims.')
    expect(JSON.stringify(completion.mock.calls[0][0])).not.toContain('TODAY_SECRET')
  })
})

describe('loadAvailablePersona', () => {
  it('hides held, hidden or age-gated personas', async () => {
    store.set('h', { visible: false, reviewRequired: false, ageGate: false })
    store.set('r', { visible: true, reviewRequired: true, ageGate: false })
    store.set('g', { visible: true, reviewRequired: false, ageGate: true })
    expect(await loadAvailablePersona('h')).toBeUndefined()
    expect(await loadAvailablePersona('r')).toBeUndefined()
    expect(await loadAvailablePersona('g')).toBeUndefined()
    expect(await loadAvailablePersona(undefined)).toBeUndefined()
  })
})
