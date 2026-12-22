import { describe, it, expect, vi, beforeEach } from 'vitest'

const { store, permits, completion } = vi.hoisted(() => ({ store: new Map<string, any>(), permits: vi.fn(), completion: vi.fn() }))
vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: vi.fn(),
  db: {
    collection: (name: string) => ({
      doc: (id: string) => ({
        get: async () => ({ exists: store.has(`${name}/${id}`), data: () => store.get(`${name}/${id}`) }),
      }),
    }),
    getAll: async (ref: any) => [ref],
  },
}))
vi.mock('./registry', () => ({
  storedProfiles: () => new Map([...store].map(([path, row]) => [path.split('/')[1], row])),
}))
vi.mock('../middleware/requirePro', () => ({ requirePro: vi.fn() }))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: vi.fn() }))
vi.mock('../services/aiClient', () => ({ chatCompletion: completion, activeChatModel: () => 'm', hasAiSelection: () => false, resolveProviders: () => ({ primary: { name: 'p', chatModel: 'm' } }), resolveVoiceProvider: () => ({ name: 'p', chatModel: 'm' }) }))
vi.mock('../services/hostedConversation', () => ({ permitsHostedConversation: permits }))

import { applyShareFlags, loadAvailablePersona } from './turn'
import { personasCollection, personaChatsCollection } from './schema'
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
    store.set(`${personasCollection()}/p1`, { id: 'p1', visible: true, reviewRequired: false, systemPrompt: 'PERSONA_PROMPT '.repeat(20) })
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
})

describe('loadAvailablePersona', () => {
  it('honors a review hold on a bundled profile even for an existing chat', async () => {
    const key = personasCollection() + '/alan-turing'
    store.set(key, { id: 'alan-turing', visible: true, reviewRequired: true })
    try { expect(await loadAvailablePersona('alan-turing')).toBeUndefined() }
    finally { store.delete(key) }
  })
  it('resolves published gallery IDs for voice and text without reseeding', async () => {
    expect(await loadAvailablePersona('nikola-tesla')).toMatchObject({ kind: 'historical', name: 'Nikola Tesla' })
    expect(await loadAvailablePersona('actus-bold')).toMatchObject({ kind: 'original', name: 'Actus Bold' })
  })
  it('hides held or hidden personas', async () => {
    store.set(`${personasCollection()}/h`, { visible: false, reviewRequired: false })
    store.set(`${personasCollection()}/r`, { visible: true, reviewRequired: true })
    expect(await loadAvailablePersona('h')).toBeUndefined()
    expect(await loadAvailablePersona('r')).toBeUndefined()
    expect(await loadAvailablePersona(undefined)).toBeUndefined()
  })
})
