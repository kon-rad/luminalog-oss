import { beforeEach, describe, expect, it, vi } from 'vitest'
const state = vi.hoisted(() => ({ deleting: false, writes: [] as unknown[] }))
vi.mock('../config', () => ({ config: { BASE_CHAIN: 'base' } }))
vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: (_req: any, _res: any, next: any) => next(),
  db: {
    collection: (name: string) => ({ doc: (uid: string) => ({ path: `${name}/${uid}` }) }),
    runTransaction: async (fn: any) => fn({
      get: async (ref: any) => ref.path.startsWith('accountDeletionMarkers/')
        ? { exists: state.deleting }
        : { data: () => ({ constellation: { version: 2 } }) },
      set: (_ref: any, value: unknown) => state.writes.push(value),
    }),
  },
}))
vi.mock('../services/constellation/constellationService', () => ({ getConstellation: vi.fn() }))
vi.mock('../services/chain/soulService', () => ({ ensureSoulMinted: vi.fn(), refreshSoulImage: vi.fn(async () => {}) }))
import { putConstellationHandler } from './soul'

describe('soul constellation account deletion fence', () => {
  beforeEach(() => { state.deleting = false; state.writes = [] })
  function request() {
    const req: any = { uid: 'alice', body: { points: [] } }
    const res: any = { status: vi.fn().mockReturnThis(), json: vi.fn().mockReturnThis() }
    return { req, res }
  }
  it('writes for an active user', async () => {
    const { req, res } = request()
    await putConstellationHandler(req, res)
    expect(res.status).toHaveBeenCalledWith(200)
    expect(state.writes).toHaveLength(1)
  })
  it('rejects an update after deletion marker creation', async () => {
    state.deleting = true
    const { req, res } = request()
    await putConstellationHandler(req, res)
    expect(res.status).toHaveBeenCalledWith(403)
    expect(state.writes).toHaveLength(0)
  })
})
