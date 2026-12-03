import { Router } from 'express'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { requireAiConsent } from '../middleware/requireAiConsent'
import { aiSelectionMiddleware, AiSelectionError } from '../services/aiSelection'
import { listAiModels } from '../services/aiClient'

// Mount before /v1/ai subrouters so streaming text chat and entry AI
// share the same request-local context. Existing route entitlement gates remain.
export const aiSettingsRouter = Router()
aiSettingsRouter.use((req, res, next) => {
  if (/^\/voice-turn(?:\/|$)/i.test(req.path)) { next(); return }
  aiSelectionMiddleware(req, res, next)
})
aiSettingsRouter.get('/models', firebaseAuth, requireAiConsent, async (_req, res) => {
  res.setHeader('Cache-Control', 'no-store')
  try { res.json(await listAiModels()) }
  catch (error) {
    res.status(error instanceof AiSelectionError ? 400 : 502).json({
      error: error instanceof AiSelectionError ? error.message : 'AI model discovery failed',
    })
  }
})
