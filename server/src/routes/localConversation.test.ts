import { _setVaultCatalogForTests } from '../services/vault/accountBackend'
import { vaultStoreWith } from '../services/vault/vaultFixture'
import { afterEach, describe, expect, it, vi } from 'vitest'

const { get, completion, index } = vi.hoisted(() => ({
  get: vi.fn(), completion: vi.fn(), index: vi.fn(),
}))
vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: vi.fn(), db: { collection: () => ({ doc: () => ({}) }), getAll: async () => [await get()] },
}))
vi.mock('../middleware/requireCredits', () => ({ creditsGate: () => function requireCredits(_req: any, _res: any, next: any) { next() } }))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: vi.fn() }))
vi.mock('../services/aiClient', () => ({ chatCompletion: completion }))
vi.mock('../services/ragStore', () => ({ indexEntryChunks: index }))
vi.mock('../services/constellation/constellationService', () => ({ updateConstellationForDay: vi.fn() }))
vi.mock('../services/ragGraph', () => ({ computeJournalGraph: vi.fn() }))
import { chatHandler } from './chat'
import { voiceTurnHandler } from './voiceTurn'
import { userFactsHandler } from './userFacts'
import { indexHandler } from './rag'

afterEach(() => _setVaultCatalogForTests())

describe('stored local conversation provenance', () => {
  it('blocks a missing, deleted or differently owned chat before indexing', async () => {
    for (const record of [undefined, { userId: 'another-user' }]) {
      const store = await vaultStoreWith(record?.userId ?? 'owner', record ? [{ itemId: 'c1' }] : [])
      _setVaultCatalogForTests(() => store)
      const res: any = { status: vi.fn().mockReturnThis(), json: vi.fn() }
      await indexHandler({ uid: 'owner', body: { entryId: 'chat:c1', chunks: ['turn'] } } as any, res)
      expect(res.status).toHaveBeenCalledWith(403)
      expect(index).not.toHaveBeenCalled()
    }
  })

  it('builds the first question from caller-supplied context without a real user turn', async () => {
    const store = await vaultStoreWith('owner', [{ itemId: 'chat1' }])
    _setVaultCatalogForTests(() => store)
    completion.mockResolvedValue(new Response('', { status: 503 }))
    const res: any = { status: vi.fn().mockReturnThis(), json: vi.fn() }
    const body = { chatId: 'chat1', opening: true, history: [], memoryContext: 'Learning violin', recentThreads: 'First rehearsal' }
    await chatHandler({ uid: 'owner', body } as any, res)
    const [messages] = completion.mock.lastCall!
    expect(messages).toHaveLength(2)
    expect(messages[0].content).toContain('Learning violin')
    expect(messages[1].content).toContain('First rehearsal')
    expect(messages[1].content).toContain('opening question')
    completion.mockClear()
    await chatHandler({ uid: 'owner', body: { ...body, history: [{ role: 'user', content: 'already started' }] } } as any, res)
    expect(res.status).toHaveBeenCalledWith(400)
    expect(completion).not.toHaveBeenCalled()
  })

  for (const marker of ['qwen', null, true, '']) {
    it('blocks hosted text, voice and indexing for marker ' + JSON.stringify(marker), async () => {
      const store = await vaultStoreWith('owner', [{ itemId: 'chat1', flags: { localModel: marker } }])
      _setVaultCatalogForTests(() => store)
      for (const handler of [chatHandler, voiceTurnHandler, indexHandler, userFactsHandler]) {
        const res: any = { status: vi.fn().mockReturnThis(), json: vi.fn() }
        const body = { chatId: 'chat1', history: [], message: 'turn', entries: [{ id: 'call:chat1', sourceKind: 'voiceCall', date: '2026-01-01', title: '', text: 'turn' }], facts: [], rejected: [], entryId: 'chat:chat1', chunks: ['turn'] }
        await handler({ uid: 'owner', body } as any, res)
        expect(res.status).toHaveBeenCalledWith(403)
      }
      expect(completion).not.toHaveBeenCalled()
      expect(index).not.toHaveBeenCalled()
    })
  }
})
