import { Router } from 'express'
import { deletionRuntimeReadiness } from './scheduler'

/** The destructive deletion implementation is deliberately not mountable until
 * every readiness gate is implemented and verified. Environment variables alone
 * cannot bypass these gates. No requests to this route mutate any data. */
export function createDisabledDeletionRoute(enabled: boolean): Router {
  const router = Router()
  router.use((_req, res) => {
    const readiness = deletionRuntimeReadiness()
    if (!enabled || !readiness.ready) {
      res.status(503).json({ error: 'Account deletion is temporarily unavailable' })
      return
    }
    // Future activation requires explicit implementation, not just a flag.
    res.status(503).json({ error: 'Account deletion is temporarily unavailable' })
  })
  return router
}
