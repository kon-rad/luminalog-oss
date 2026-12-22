import { expect, it, vi } from 'vitest'

const collection = vi.hoisted(() => vi.fn())
vi.mock('../middleware/firebaseAuth', () => ({ db: { collection }, firebaseAuth: vi.fn() }))
import { recordPersonaConversationHandler } from './personas'

it('retires the legacy rating route without reading historical transcripts', async () => {
  const res = { status: vi.fn().mockReturnThis(), json: vi.fn() }
  await recordPersonaConversationHandler({ uid: 'owner', params: { id: 'mentor', chatId: 'call-1' } } as any, res as any)
  expect(res.status).toHaveBeenCalledWith(410)
  expect(collection).not.toHaveBeenCalled()
})
