import { beforeEach, describe, expect, it, vi } from 'vitest'

const { recordMock } = vi.hoisted(() => ({ recordMock: vi.fn() }))
vi.mock('../middleware/firebaseAuth', () => ({ firebaseAuth: vi.fn() }))
vi.mock('../personas/store', () => ({
  PersonaStoreUnavailableError: class extends Error {},
  deletePersonaFavoriteInDb: vi.fn(),
  getAvailablePersonaFromDb: vi.fn(),
  isPersonaFavoriteInDb: vi.fn(),
  listAvailablePersonasFromDb: vi.fn(),
  listCompanionPersonasFromDb: vi.fn(),
  recordPersonaConversationInDb: recordMock,
  setPersonaFavoriteInDb: vi.fn(),
}))

import { recordPersonaConversationHandler } from './personas'

async function send(uid: string, chatId: string, rating?: unknown) {
  const res: any = {
    code: 200,
    status(code: number) { this.code = code; return this },
    json(body: any) { this.body = body; return this },
  }
  await recordPersonaConversationHandler({ uid, params: { id: 'mentor', chatId }, body: { rating } } as any, res)
  return res
}

beforeEach(() => {
  recordMock.mockReset()
})

describe('persona activity aggregation handler', () => {
  it('maps ok, missing, forbidden and rated outcomes to HTTP status codes', async () => {
    recordMock.mockResolvedValueOnce('ok')
    expect((await send('user-1', 'call-1', 5)).code).toBe(200)
    recordMock.mockResolvedValueOnce('missing')
    expect((await send('user-1', 'call-1')).code).toBe(404)
    recordMock.mockResolvedValueOnce('forbidden')
    expect((await send('user-2', 'call-1')).code).toBe(403)
    recordMock.mockResolvedValueOnce('rated')
    expect((await send('user-1', 'call-1', 3)).code).toBe(409)
  })

  it('rejects invalid rating or identifiers before hitting Postgres', async () => {
    expect((await send('user-1', 'call-1', 6)).code).toBe(400)
    expect((await send('user-1', 'call-1', 0)).code).toBe(400)
    expect((await send('user-1', '../bad')).code).toBe(400)
    expect(recordMock).not.toHaveBeenCalled()
  })
})
