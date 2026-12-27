import { Router, Request, Response } from 'express'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { companionCard, withSeedGallery } from '../personas/companions'
import { directoryPage, directoryRequest } from '../personas/directoryPage'
import { PERSONA_CATEGORIES, toPublicPersona } from '../personas/schema'
import {
  PersonaStoreUnavailableError,
  deletePersonaFavoriteInDb,
  getAvailablePersonaFromDb,
  isPersonaFavoriteInDb,
  listAvailablePersonasFromDb,
  listCompanionPersonasFromDb,
  setPersonaFavoriteInDb,
} from '../personas/store'

/**
 * Persona catalogue and per-user favorites, backed exclusively by Postgres
 * (`personas`, `persona_favorites`). No persona data is read from or written
 * to Firebase. Directory responses exclude the system prompt; hidden and review-held
 * personas look like they do not exist.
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
    // Only clients that render attribution should receive licensed galleries.
    const expanded = req.query.gallery === '1'
    const personas = await listCompanionPersonasFromDb()
    const cards = personas
      .map(p => companionCard(withSeedGallery(p)))
      .map(card => !expanded && card.credits?.length
        ? { ...card, images: [], avatarURL: undefined, thumbnail: undefined, credits: undefined }
        : card)
    res.json(cards)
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

// The retired ratings protocol required a Firestore transcript.
export async function recordPersonaConversationHandler(_req: Request, res: Response): Promise<void> {
  res.status(410).json({ error: 'Legacy persona ratings are no longer available' })
}

personasRouter.get('/', firebaseAuth, listPersonasHandler)
personasRouter.post('/directory', firebaseAuth, async (req, res) => {
  res.setHeader('Cache-Control', 'private, no-store')
  const input = directoryRequest.safeParse(req.body)
  if (!input.success) { res.status(400).json({ error: 'Invalid directory request' }); return }
  try { res.json(await directoryPage(input.data)) }
  catch (err) {
    console.error('[personas] directory:', err)
    res.status(503).json({ error: 'Directory temporarily unavailable' })
  }
})
personasRouter.get('/companions', firebaseAuth, listCompanionsHandler)
personasRouter.get('/:id', firebaseAuth, getPersonaHandler)
personasRouter.put('/:id/favorite', firebaseAuth, putFavoriteHandler)
personasRouter.delete('/:id/favorite', firebaseAuth, deleteFavoriteHandler)
personasRouter.put('/:id/conversations/:chatId', firebaseAuth, recordPersonaConversationHandler)
