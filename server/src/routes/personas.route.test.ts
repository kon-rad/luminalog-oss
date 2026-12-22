import { describe, it, expect, vi, beforeEach } from 'vitest'

const { personasMap, favsSet, completion } = vi.hoisted(() => ({
  personasMap: new Map<string, any>(),
  favsSet: new Set<string>(),
  completion: vi.fn(),
}))

vi.mock('../middleware/firebaseAuth', () => ({ firebaseAuth: vi.fn(), db: {} }))
vi.mock('../middleware/requirePro', () => ({ requirePro: vi.fn() }))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: vi.fn() }))
vi.mock('../services/aiClient', () => ({ chatCompletion: completion, activeChatModel: () => 'm' }))
vi.mock('../services/hostedConversation', () => ({
  permitsHostedConversation: async () => true,
  permitsTemporaryCompanion: async () => true,
}))
vi.mock('../personas/store', () => {
  const available = (p: any) => !!p && p.visible === true && p.reviewRequired !== true
  return {
    PersonaStoreUnavailableError: class extends Error {},
    getAvailablePersonaFromDb: async (id: string) => {
      const p = personasMap.get(id)
      return available(p) ? p : undefined
    },
    listAvailablePersonasFromDb: async (uid: string, category?: string) => ({
      personas: [...personasMap.values()]
        .filter(p => available(p) && (!category || p.category === category))
        .sort((a, b) => a.sortOrder - b.sortOrder),
      favoriteIds: new Set([...favsSet].filter(k => k.startsWith(`${uid}:`)).map(k => k.slice(uid.length + 1))),
    }),
    listCompanionPersonasFromDb: async (expanded = true) =>
      [...personasMap.values()]
        .filter(p => available(p) && !p.ageGate && (expanded ? p.kind !== 'living' : (p.id.startsWith('companion-') || p.kind === 'historical')))
        .sort((a, b) => a.sortOrder - b.sortOrder),
    isPersonaFavoriteInDb: async (uid: string, id: string) => favsSet.has(`${uid}:${id}`),
    setPersonaFavoriteInDb: async (uid: string, id: string) => {
      const p = personasMap.get(id)
      if (!available(p)) return false
      favsSet.add(`${uid}:${id}`)
      return true
    },
    deletePersonaFavoriteInDb: async (uid: string, id: string) => {
      favsSet.delete(`${uid}:${id}`)
    },
    recordPersonaConversationInDb: vi.fn(),
  }
})

import {
  listPersonasHandler,
  listCompanionsHandler,
  getPersonaHandler,
  putFavoriteHandler,
  deleteFavoriteHandler,
} from './personas'
import { chatHandler } from './chat'

const base = {
  tagline: 'tag', description: 'A description that is long enough.', category: 'Mentors and Coaches', tags: [],
  kind: 'original', gender: 'female', isFictional: true, ageGate: false, openingLine: 'Hi',
  imagePrompt: 'x'.repeat(50), voiceId: 'af_bella', voiceProvider: 'kokoro', reviewRequired: false, visible: true, version: 1, images: [],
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
  personasMap.clear(); favsSet.clear(); completion.mockReset(); vi.spyOn(console, 'error').mockImplementation(() => {})
  personasMap.set('b', persona('b', { sortOrder: 2 }))
  personasMap.set('a', persona('a', { sortOrder: 1, category: 'Companions' }))
  personasMap.set('companion-0001', persona('companion-0001', { sortOrder: 3, voiceId: 'af_sarah', gender: 'female' }))
  personasMap.set('hidden', persona('hidden', { visible: false }))
  personasMap.set('review', persona('review', { reviewRequired: true }))
})

describe('persona catalogue (Postgres)', () => {
  it('lists only visible, reviewed personas, ordered, without the prompt', async () => {
    const r = await call(listPersonasHandler, 'u1')
    expect(r.body.personas.map((p: any) => p.id)).toEqual(['a', 'b', 'companion-0001'])
    expect(JSON.stringify(r.body)).not.toContain('PERSONA_PROMPT')
    expect(r.body.personas.every((p: any) => p.isFavorite === false && !('systemPrompt' in p))).toBe(true)
  })
  it('companions endpoint returns voiceId, voiceProvider and gender for default and gallery=1 queries', async () => {
    const basic = await call(listCompanionsHandler, 'u1')
    expect(basic.body).toHaveLength(1)
    expect(basic.body[0]).toMatchObject({ id: 'companion-0001', voiceId: 'af_sarah', voiceProvider: 'kokoro', gender: 'female' })
    expect('systemPrompt' in basic.body[0]).toBe(false)

    const expanded = await call(listCompanionsHandler, 'u1', {}, { gallery: '1' })
    expect(expanded.body.map((p: any) => p.id)).toEqual(['a', 'b', 'companion-0001'])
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

describe('favorites (Postgres)', () => {
  it('round trips, is per user and idempotent', async () => {
    await call(putFavoriteHandler, 'u1', { id: 'a' })
    await call(putFavoriteHandler, 'u1', { id: 'a' })
    expect(favsSet.has('u1:a')).toBe(true)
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
    expect(favsSet.size).toBe(0)
  })
  it('lets a user unfavorite a persona that was hidden later, but only their own favorite', async () => {
    favsSet.add('u1:hidden')
    favsSet.add('u2:hidden')
    expect((await call(deleteFavoriteHandler, 'u1', { id: 'hidden' })).body).toEqual({ isFavorite: false })
    expect([...favsSet]).toEqual(['u2:hidden'])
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
    personasMap.set('real', persona('real', { kind: 'historical' }))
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
