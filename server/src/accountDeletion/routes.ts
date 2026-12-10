import { Router, type Request, type Response } from 'express'
import type { DeletionStore } from './job'

type Identity = { uid: string; auth_time?: number }
type TokenVerifier = (token: string) => Promise<Identity>
const RECENT_AUTH_SECONDS = 5 * 60

/** Factory only: do not mount until every deletion adapter and worker is verified. */
export function createDeletionRouter(store: DeletionStore, verifyToken: TokenVerifier, now: () => number = Date.now): Router {
  const router = Router()
  async function identity(req: Request, res: Response): Promise<Identity | null> {
    const authorization = req.headers.authorization
    if (!authorization?.startsWith('Bearer ')) { res.status(401).json({ error: 'Authentication required' }); return null }
    try { return await verifyToken(authorization.slice(7)) }
    catch { res.status(401).json({ error: 'Invalid or expired token' }); return null }
  }
  router.post('/', async (req, res) => {
    const user = await identity(req, res)
    if (!user) return
    const age = Math.floor(now() / 1000) - (user.auth_time ?? 0)
    if (!Number.isFinite(age) || age < 0 || age > RECENT_AUTH_SECONDS || !user.auth_time) {
      res.status(401).json({ error: 'Recent authentication required' }); return
    }
    try {
      const job = await store.start(user.uid, now())
      res.status(202).json({ status: job.state })
    } catch { res.status(503).json({ error: 'Unable to start deletion' }) }
  })
  router.get('/', async (req, res) => {
    const user = await identity(req, res)
    if (!user) return
    try {
      const job = await store.get(user.uid)
      if (!job) { res.status(404).json({ error: 'Deletion request not found' }); return }
      res.json({ status: job.state })
    } catch { res.status(503).json({ error: 'Deletion status unavailable' }) }
  })
  return router
}
