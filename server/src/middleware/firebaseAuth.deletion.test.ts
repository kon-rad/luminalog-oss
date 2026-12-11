import { beforeEach, describe, expect, it, vi } from 'vitest'

const state = vi.hoisted(() => ({ exists: false, fails: false, uid: 'owner' }))
vi.mock('../config', () => ({ config: { FIREBASE_SERVICE_ACCOUNT_JSON: '{}' } }))
vi.mock('firebase-admin', () => {
  const admin: any = {
    apps: [{}],
    credential: { cert: vi.fn() },
    firestore: () => ({ collection: () => ({ doc: () => ({ get: async () => {
      if (state.fails) throw new Error('offline')
      return { exists: state.exists }
    } }) }) }),
    auth: () => ({ verifyIdToken: async () => ({ uid: state.uid }) }),
  }
  return { default: admin }
})
import { firebaseAuth } from './firebaseAuth'

describe('firebaseAuth account deletion marker', () => {
  beforeEach(() => { state.exists = false; state.fails = false })
  function request() {
    const req: any = { headers: { authorization: 'Bearer fixture' }, baseUrl: '', path: '/' }
    const res: any = { status: vi.fn().mockReturnThis(), json: vi.fn().mockReturnThis() }
    return { req, res, next: vi.fn() }
  }
  it('allows active accounts', async () => {
    const { req, res, next } = request()
    await firebaseAuth(req, res, next)
    expect(next).toHaveBeenCalledOnce()
    expect(req.uid).toBe('owner')
  })
  it('rejects accounts being deleted', async () => {
    state.exists = true
    const { req, res, next } = request()
    await firebaseAuth(req, res, next)
    expect(res.status).toHaveBeenCalledWith(403)
    expect(next).not.toHaveBeenCalled()
  })
  it('fails closed when the marker store cannot be read', async () => {
    state.fails = true
    const { req, res, next } = request()
    await firebaseAuth(req, res, next)
    expect(res.status).toHaveBeenCalledWith(503)
    expect(next).not.toHaveBeenCalled()
  })
})
