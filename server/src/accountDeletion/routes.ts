import { Router, type Request, type Response } from 'express'

type Identity = { uid: string; auth_time?: number }
const RECENT_AUTH_SECONDS = 5 * 60

export interface AccountDeletionDeps {
  /** Verify a Firebase ID token. Deliberately without a revocation check, so a retry
   * after a partial failure (user already deleted) still identifies the account. */
  verifyToken: (token: string) => Promise<Identity>
  consumeProof?: (uid: string, proof: unknown) => boolean
  now?: () => number
  /** Delete the Firebase Auth user. Must succeed if the user is already gone. */
  deleteAuthUser: (uid: string) => Promise<void>
  /** Delete the user's Firestore documents, vectors and S3 objects. Idempotent. */
  deleteUserData: (uid: string) => Promise<void>
  /** Called once Auth is deleted, so this process rejects the deleted uid's remaining tokens. */
  onAuthDeleted?: (uid: string) => void
}

/**
 * POST /v1/account/deletion: delete the caller's account in one request.
 * 1. Require a recent sign-in (or a wallet re-auth proof).
 * 2. Delete the Firebase Auth user, so the account can no longer sign in.
 * 3. Delete the user's Firestore data, vectors and S3 media.
 * There is no job, marker, lease or scheduler. If step 3 fails the response is 500
 * and the same request can be sent again while the token is still within the recent-sign-in window.
 */
export function createDeletionRouter(d: AccountDeletionDeps): Router {
  const router = Router()
  const now = d.now ?? Date.now
  const consumeProof = d.consumeProof ?? (() => false)
  router.post('/', async (req: Request, res: Response) => {
    const authorization = req.headers.authorization
    if (!authorization?.startsWith('Bearer ')) { res.status(401).json({ error: 'Authentication required' }); return }
    let user: Identity
    try { user = await d.verifyToken(authorization.slice(7)) }
    catch { res.status(401).json({ error: 'Invalid or expired token' }); return }
    const age = Math.floor(now() / 1000) - (user.auth_time ?? 0)
    const recent = Boolean(user.auth_time) && Number.isFinite(age) && age >= 0 && age <= RECENT_AUTH_SECONDS
    if (!recent && !consumeProof(user.uid, req.body?.deletionProof)) {
      res.status(401).json({ error: 'Recent authentication required' }); return
    }
    try {
      await d.deleteAuthUser(user.uid)
      d.onAuthDeleted?.(user.uid)
      await d.deleteUserData(user.uid)
      res.set('Cache-Control', 'no-store').json({ status: 'completed' })
    } catch (error) {
      console.error('[account-deletion] failed', user.uid, (error as Error).message)
      res.status(500).json({ error: 'Account deletion did not finish. Try again.' })
    }
  })
  return router
}
