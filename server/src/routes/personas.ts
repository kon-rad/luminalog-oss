import { Router, Request, Response } from 'express'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { companionCard, withSeedGallery } from '../personas/companions'
import { PERSONA_CATEGORIES, toPublicPersona } from '../personas/schema'
import {
  PersonaStoreUnavailableError,
  deletePersonaFavoriteInDb,
  getAvailablePersonaFromDb,
  isPersonaFavoriteInDb,
  listAvailablePersonasFromDb,
  listCompanionPersonasFromDb,
  recordPersonaConversationInDb,
  setPersonaFavoriteInDb,
} from '../personas/store'

/**
 * Persona catalogue, favorites and conversation activity, backed exclusively by
 * Postgres (`personas`, `persona_favorites`, `persona_conversation_stats`).
 * No persona data is read from or written to Firebase. `systemPrompt` never
 * leaves the server; hidden and review-held personas look like they do not exist.
 */
export const personasRouter = Router()

function handleStoreError(res: Response, err: unknown, fallback: string): void {
  console.error('[personas]', err)
  if (err instanceof PersonaStoreUnavailableError) {
    res.status(503).json({ error: 'Persona service unavailable' })
    return
  }
  res.status(500).json({ error: fallback })
}

export async function listPersonasHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    const category = typeof req.query.category === 'string' ? req.query.category : undefined
    if (category !== undefined && !(PERSONA_CATEGORIES as readonly string[]).includes(category)) {
      res.status(400).json({ error: 'Unknown category' })
      return
    }
    const { personas, favoriteIds } = await listAvailablePersonasFromDb(uid, category)
    res.json({ personas: personas.map(p => toPublicPersona(withSeedGallery(p), favoriteIds.has(p.id))) })
  } catch (err) {
    handleStoreError(res, err, 'Could not load personas')
  }
}

export async function listCompanionsHandler(req: Request, res: Response): Promise<void> {
  try {
    const expanded = req.query.gallery === '1'
    const personas = await listCompanionPersonasFromDb(expanded)
    res.json(personas.map(p => companionCard(withSeedGallery(p))))
  } catch (err) {
    handleStoreError(res, err, 'Could not load companions')
  }
}

export async function getPersonaHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    const id = String(req.params.id)
    const [persona, isFavorite] = await Promise.all([
      getAvailablePersonaFromDb(id),
      isPersonaFavoriteInDb(uid, id),
    ])
    if (!persona) { res.status(404).json({ error: 'Persona not found' }); return }
    res.json({ persona: toPublicPersona(withSeedGallery(persona), isFavorite) })
  } catch (err) {
    handleStoreError(res, err, 'Could not load persona')
  }
}

export async function putFavoriteHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    const saved = await setPersonaFavoriteInDb(uid, String(req.params.id))
    if (!saved) { res.status(404).json({ error: 'Persona not found' }); return }
    res.json({ isFavorite: true })
  } catch (err) {
    handleStoreError(res, err, 'Could not save favorite')
  }
}

export async function deleteFavoriteHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    // No availability check: a user can always remove their own favorite, even after a persona is hidden.
    const id = String(req.params.id)
    if (!/^[a-z0-9-]+$/.test(id)) { res.status(404).json({ error: 'Persona not found' }); return }
    await deletePersonaFavoriteInDb(uid, id)
    res.json({ isFavorite: false })
  } catch (err) {
    handleStoreError(res, err, 'Could not remove favorite')
  }
}

/** One receipt per conversation makes aggregate updates safe to retry. */
export async function recordPersonaConversationHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const id = String(req.params.id), chatId = String(req.params.chatId)
  if (!/^[a-z0-9-]+$/.test(id) || !/^[a-zA-Z0-9-]+$/.test(chatId)) {
    res.status(400).json({ error: 'Invalid identifier' })
    return
  }
  const score = req.body?.rating
  if (score !== undefined && (!Number.isInteger(score) || score < 1 || score > 5)) {
    res.status(400).json({ error: 'Rating must be 1 to 5' })
    return
  }
  try {
    const outcome = await recordPersonaConversationInDb(uid, id, chatId, score)
    if (outcome === 'missing') { res.status(404).json({ error: 'Persona not found' }); return }
    if (outcome === 'forbidden') { res.status(403).json({ error: 'Conversation unavailable' }); return }
    if (outcome === 'rated') { res.status(409).json({ error: 'Call already rated' }); return }
    res.json({ saved: true })
  } catch (err) {
    handleStoreError(res, err, 'Could not save persona activity')
  }
}

personasRouter.get('/', firebaseAuth, listPersonasHandler)
personasRouter.get('/companions', firebaseAuth, listCompanionsHandler)
personasRouter.get('/:id', firebaseAuth, getPersonaHandler)
personasRouter.put('/:id/favorite', firebaseAuth, putFavoriteHandler)
personasRouter.delete('/:id/favorite', firebaseAuth, deleteFavoriteHandler)
personasRouter.put('/:id/conversations/:chatId', firebaseAuth, recordPersonaConversationHandler)
