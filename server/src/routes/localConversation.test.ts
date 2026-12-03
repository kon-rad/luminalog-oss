import { describe, expect, it, vi } from 'vitest'

const { get, completion, index } = vi.hoisted(() => ({
  get: vi.fn(), completion: vi.fn(), index: vi.fn(),
}))
vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: vi.fn(), db: { collection: () => ({ doc: () => ({}) }), getAll: async () => [await get()] },
}))
vi.mock('../middleware/requirePro', () => ({ requirePro: vi.fn() }))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: vi.fn() }))
vi.mock('../services/aiClient', () => ({ chatCompletion: completion }))
vi.mock('../services/ragStore', () => ({ indexEntryChunks: index }))
vi.mock('../services/constellation/constellationService', () => ({ updateConstellationForDay: vi.fn() }))
vi.mock('../services/ragGraph', () => ({ computeJournalGraph: vi.fn() }))
import { chatHandler } from './chat'
import { voiceTurnHandler } from './voiceTurn'
import { userFactsHandler } from './userFacts'
import { indexHandler } from './rag'

describe('stored local conversation provenance', () => {
  it('blocks a missing, deleted or differently owned chat before indexing', async () => {
    for (const record of [undefined, { userId: 'another-user' }]) {
      get.mockResolvedValue({ data: () => record })
      const res: any = { status: vi.fn().mockReturnThis(), json: vi.fn() }
      await indexHandler({ uid: 'owner', body: { entryId: 'chat:c1', chunks: ['turn'] } } as any, res)
      expect(res.status).toHaveBeenCalledWith(403)
      expect(index).not.toHaveBeenCalled()
    }
  })

  for (const marker of ['qwen', null, false, '']) {
    it('blocks hosted text, voice and indexing for marker ' + JSON.stringify(marker), async () => {
      get.mockResolvedValue({ data: () => ({ userId: 'owner', localModelID: marker }) })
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
