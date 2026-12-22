import { describe, it, expect, vi, beforeEach } from 'vitest'

const { store, completion, col } = vi.hoisted(() => {
  const store = new Map<string, Map<string, any>>()
  const col = (name: string) => {
    if (!store.has(name)) store.set(name, new Map())
    const m = store.get(name)!
    return {
      doc: (id: string) => ({
        get: async () => ({ exists: m.has(id), data: () => m.get(id) }),
        set: async (v: any) => { m.set(id, v) },
        delete: async () => { m.delete(id) },
      }),
      get: async () => ({ docs: [...m.values()].map(v => ({ data: () => v })) }),
      where: (_f: string, _o: string, uid: string) => ({
        get: async () => ({ docs: [...m.values()].filter(v => v.uid === uid).map(v => ({ data: () => v })) }),
      }),
    }
  }
  return { store, completion: vi.fn(), col }
})
vi.mock('../middleware/firebaseAuth', () => ({ firebaseAuth: vi.fn(), db: { collection: col } }))
vi.mock('../personas/registry', () => ({ storedProfiles: () => store.get(personasCollection()) }))
vi.mock('../middleware/requirePro', () => ({ requirePro: vi.fn() }))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: vi.fn() }))
vi.mock('../services/aiClient', () => ({ chatCompletion: completion, activeChatModel: () => 'm' }))
vi.mock('../services/hostedConversation', () => ({ permitsHostedConversation: async () => true }))

import { listCompanionsHandler, listPersonasHandler, getPersonaHandler, putFavoriteHandler, deleteFavoriteHandler } from './personas'
import { chatHandler } from './chat'
import { personasCollection } from '../personas/schema'

const base = {
  tagline: 'tag', description: 'A description that is long enough.', category: 'Mentors and Coaches', tags: [],
  kind: 'original', gender: 'female', isFictional: true, ageGate: false, openingLine: 'Hi',
  imagePrompt: 'x'.repeat(50), voiceId: 'v', voiceProvider: 'p', reviewRequired: false, visible: true, version: 1,
}
const persona = (id: string, over: any = {}) => ({ ...base, id, name: id, systemPrompt: `PERSONA_PROMPT_${id}`, sortOrder: 0, ...over })

function res() {
  const r: any = {}
  r.status = vi.fn((c: number) => { r.code = c; return r })
  r.json = vi.fn((b: any) => { r.body = b; return r })
  return r
}
const call = async (h: any, uid: string, params: any = {}, query: any = {}) => {
  const r = res(); await h({ uid, params, query } as any, r); return r
}

beforeEach(() => {
  store.clear(); completion.mockReset(); vi.spyOn(console, 'error').mockImplementation(() => {})
  const m = new Map<string, any>()
  m.set('b', persona('b', { sortOrder: 2 }))
  m.set('a', persona('a', { sortOrder: 1, category: 'Companions' }))
  m.set('hidden', persona('hidden', { visible: false }))
  m.set('review', persona('review', { reviewRequired: true }))
  store.set(personasCollection(), m)
})

describe('persona catalogue', () => {
  it('lists only visible, reviewed personas, ordered, without the prompt', async () => {
    const r = await call(listPersonasHandler, 'u1')
    expect(r.body.personas.map((p: any) => p.id)).toEqual(['a', 'b'])
    expect(JSON.stringify(r.body)).not.toContain('PERSONA_PROMPT')
    expect(r.body.personas.every((p: any) => p.isFavorite === false && !('systemPrompt' in p))).toBe(true)
  })
  it('filters by category and rejects an unknown one', async () => {
    expect((await call(listPersonasHandler, 'u1', {}, { category: 'Companions' })).body.personas.map((p: any) => p.id)).toEqual(['a'])
    expect((await call(listPersonasHandler, 'u1', {}, { category: 'Nope' })).code).toBe(400)
  })
  it('detail hides prompt, and 404s unknown, hidden and review-held', async () => {
    const ok = await call(getPersonaHandler, 'u1', { id: 'a' })
    expect(ok.body.persona.id).toBe('a')
    expect('systemPrompt' in ok.body.persona).toBe(false)
    for (const id of ['nope', 'hidden', 'review']) expect((await call(getPersonaHandler, 'u1', { id })).code).toBe(404)
  })
})

describe('favorites', () => {
  it('round trips, is per user and idempotent', async () => {
    await call(putFavoriteHandler, 'u1', { id: 'a' })
    await call(putFavoriteHandler, 'u1', { id: 'a' })
    expect(store.get('personaFavorites_dev')!.has('u1_a')).toBe(true)
    const mine = await call(listPersonasHandler, 'u1')
    expect(mine.body.personas.find((p: any) => p.id === 'a').isFavorite).toBe(true)
    expect((await call(listPersonasHandler, 'u2')).body.personas.find((p: any) => p.id === 'a').isFavorite).toBe(false)
    expect((await call(getPersonaHandler, 'u1', { id: 'a' })).body.persona.isFavorite).toBe(true)
    await call(deleteFavoriteHandler, 'u1', { id: 'a' })
    const again = await call(deleteFavoriteHandler, 'u1', { id: 'a' })
    expect(again.code ?? 200).toBe(200)
    expect((await call(listPersonasHandler, 'u1')).body.personas.find((p: any) => p.id === 'a').isFavorite).toBe(false)
  })
  it('404s favoriting unknown or hidden personas', async () => {
    for (const id of ['nope', 'hidden', 'review']) expect((await call(putFavoriteHandler, 'u1', { id })).code).toBe(404)
    expect(store.get('personaFavorites_dev')?.size ?? 0).toBe(0)
  })
  it('lets a user unfavorite a persona that was hidden later, but only their own favorite', async () => {
    store.set('personaFavorites_dev', new Map([['u1_hidden', { uid: 'u1', personaId: 'hidden' }], ['u2_hidden', { uid: 'u2', personaId: 'hidden' }]]))
    expect((await call(deleteFavoriteHandler, 'u1', { id: 'hidden' })).body).toEqual({ isFavorite: false })
    expect([...store.get('personaFavorites_dev')!.keys()]).toEqual(['u2_hidden'])
  })
})

describe('POST /chat persona branch', () => {
  const ctx = {
    chatId: 'c1', message: 'hello', history: [], name: 'NAMEX', bio: 'BIOX', profile: {},
    journalContext: 'JOURNALX', focalEntry: 'FOCALX', memoryContext: 'MEMORYX', recentThreads: 'THREADX',
  }
  const flags = { shareMemories: true, shareJournal: true, shareBiography: true }
  const send = async (body: any) => {
    completion.mockResolvedValue(new Response('', { status: 503 }))
    const r = res(); r.setHeader = vi.fn()
    await chatHandler({ uid: 'u1', body } as any, r)
    return r
  }
  const text = () => JSON.stringify(completion.mock.lastCall![0])

  it('without personaId uses the standard prompt', async () => {
    await send(ctx)
    expect(text()).not.toContain('PERSONA_PROMPT')
    expect(text()).toContain('MEMORYX')
  })
  it('with personaId uses the persona prompt and all context by default', async () => {
    await send({ ...ctx, ...flags, personaId: 'a' })
    const t = text()
    expect(completion.mock.lastCall![0][0].content).toContain('PERSONA_PROMPT_a')
    for (const k of ['NAMEX', 'BIOX', 'JOURNALX', 'FOCALX', 'MEMORYX', 'THREADX']) expect(t).toContain(k)
  })
  it('rejects a persona turn that omits or mistypes a sharing choice', async () => {
    for (const bad of [{}, { shareMemories: true, shareJournal: true }, { ...flags, shareJournal: 'false' }]) {
      expect((await send({ ...ctx, personaId: 'a', ...bad })).code).toBe(400)
    }
    expect(completion).not.toHaveBeenCalled()
  })
  it('adds the real-person clause for historical and living personas whatever the stored prompt says', async () => {
    store.get(personasCollection())!.set('real', persona('real', { kind: 'historical' }))
    await send({ ...ctx, ...flags, personaId: 'real' })
    expect(completion.mock.lastCall![0][0].content).toContain('AI simulation inspired by a real person')
    await send({ ...ctx, ...flags, personaId: 'a' })
    expect(completion.mock.lastCall![0][0].content).not.toContain('AI simulation inspired by a real person')
  })
  it('404s unknown, hidden and review-held personas without calling the model', async () => {
    for (const personaId of ['nope', 'hidden', 'review']) {
      expect((await send({ ...ctx, ...flags, personaId })).code).toBe(404)
    }
    expect(completion).not.toHaveBeenCalled()
  })
  it('each share toggle drops exactly its context', async () => {
    const all = { memory: ['MEMORYX', 'THREADX'], journal: ['JOURNALX', 'FOCALX'], bio: ['NAMEX', 'BIOX'] }
    const cases: Array<[string, string[]]> = [
      ['shareMemories', all.memory], ['shareJournal', all.journal], ['shareBiography', all.bio],
    ]
    for (const [flag, dropped] of cases) {
      await send({ ...ctx, ...flags, personaId: 'a', [flag]: false })
      const t = text()
      for (const k of [...all.memory, ...all.journal, ...all.bio]) {
        if (dropped.includes(k)) expect(t).not.toContain(k)
        else expect(t).toContain(k)
      }
    }
  })
})

describe('expanded companion catalog', () => {
  it('repairs an old Odysseus document and does not leak hidden people or prompts', async () => {
    const db = store.get(personasCollection())!
    db.set('odysseus', persona('odysseus', { kind: 'public_domain', images: [] }))
    db.set('steve-jobs', persona('steve-jobs', { kind: 'historical', reviewRequired: true }))
    db.set('held', persona('held', { ageGate: true }))
    const cards = (await call(listCompanionsHandler, 'u', {}, { gallery: '1' })).body
    expect(cards.map((p: any) => p.id)).not.toContain('steve-jobs')
    expect(cards.map((p: any) => p.id)).not.toContain('held')
    expect(cards.every((p: any) => !('systemPrompt' in p) && !('imagePrompt' in p))).toBe(true)
    const hero = cards.find((p: any) => p.id === 'odysseus')
    expect(hero.images).toHaveLength(3)
    expect(hero.images[0]).toBe(hero.avatarURL)
    expect(hero.thumbnail).toMatch(/odysseus\/thumb.jpg$/)
    expect((await call(getPersonaHandler, 'u', { id: 'odysseus' })).body.persona.images).toEqual(hero.images)
    expect(cards.find((p: any) => p.id === 'nikola-tesla').credits).toHaveLength(3)
  })
})
