import { Router, type Request, type Response } from 'express'
import { createHash, randomBytes } from 'node:crypto'
import type { DeletionStore } from './job'

type Identity = { uid: string; auth_time?: number }
type TokenVerifier = (token: string) => Promise<Identity>
const RECENT_AUTH_SECONDS = 5 * 60

/** Routes for starting a job and reading its durable status receipt. */
export function createDeletionRouter(store: DeletionStore, verifyToken: TokenVerifier, now: () => number = Date.now, consumeProof: (uid: string, proof: unknown) => boolean = () => false, canStart: () => boolean = () => true, preflight: (uid: string) => Promise<void> = async () => {}): Router {
  const router = Router()
  async function identity(req: Request, res: Response): Promise<Identity | null> {
    const authorization = req.headers.authorization
    if (!authorization?.startsWith('Bearer ')) { res.status(401).json({ error: 'Authentication required' }); return null }
    try { return await verifyToken(authorization.slice(7)) }
    catch { res.status(401).json({ error: 'Invalid or expired token' }); return null }
  }
  router.post('/', async (req, res) => {
    if (!canStart()) { res.status(503).json({ error: 'Account deletion is temporarily unavailable' }); return }
    const user = await identity(req, res)
    if (!user) return
    const age = Math.floor(now() / 1000) - (user.auth_time ?? 0)
    const recent = Number.isFinite(age) && age >= 0 && age <= RECENT_AUTH_SECONDS && Boolean(user.auth_time)
    if (!recent && !consumeProof(user.uid, req.body?.deletionProof)) {
      res.status(401).json({ error: 'Recent authentication required' }); return
    }
    try {
      await preflight(user.uid)
      const receipt = randomBytes(32).toString('base64url')
      const receiptHash = createHash('sha256').update(receipt).digest('hex')
      const job = await store.start(user.uid, now(), receiptHash)
      res.set('Cache-Control', 'no-store').status(202).json({ status: job.state, receipt })
    } catch { res.status(503).json({ error: 'Unable to start deletion' }) }
  })
  router.get('/', async (req, res) => {
    const receipt = req.get('X-Deletion-Receipt')
    if (receipt !== undefined) {
      if (!/^[A-Za-z0-9_-]{43}$/.test(receipt)) { res.status(404).json({ error: 'Deletion request not found' }); return }
      try {
        const hash = createHash('sha256').update(receipt).digest('hex')
        const job = await store.getByReceipt(hash, now())
        if (!job) { res.status(404).json({ error: 'Deletion request not found' }); return }
        res.set('Cache-Control', 'no-store').json({ status: job.state })
      } catch { res.status(503).json({ error: 'Deletion status unavailable' }) }
      return
    }
    const user = await identity(req, res)
    if (!user) return
    try {
      const job = await store.get(user.uid)
      if (!job) { res.status(404).json({ error: 'Deletion request not found' }); return }
      res.set('Cache-Control', 'no-store').json({ status: job.state })
    } catch { res.status(503).json({ error: 'Deletion status unavailable' }) }
  })
  return router
}
