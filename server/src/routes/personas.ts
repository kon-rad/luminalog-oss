import { directoryPage, directoryRequest } from '../personas/directoryPage'
import { storedProfiles } from '../personas/registry'
import { companionCard, withSeedGallery } from '../personas/companions'
import { Router, Request, Response } from 'express'
import { firebaseAuth, db } from '../middleware/firebaseAuth'
import {
  personaFavoritesCollection, cleanImportedPersona, toPublicPersona, PERSONA_CATEGORIES, type Persona,
} from '../personas/schema'

// Profile content and media locations come from the reviewed API release.
export const personasRouter = Router()

const available = (p: Persona | undefined): p is Persona => !!p && p.visible === true && p.reviewRequired !== true
const favoriteId = (uid: string, id: string) => `${uid}_${id}`

async function loadAvailable(id: string): Promise<Persona | undefined> {
  const p = storedProfiles().get(id)
  return available(p) ? p : undefined
}

export async function listPersonasHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    const category = typeof req.query.category === 'string' ? req.query.category : undefined
    if (category !== undefined && !(PERSONA_CATEGORIES as readonly string[]).includes(category)) {
      res.status(400).json({ error: 'Unknown category' })
      return
    }
    const personas = [...storedProfiles().values()]
      .filter(p => available(p) && (!category || p.category === category))
      .sort((a, b) => a.sortOrder - b.sortOrder)
    const favs = await db.collection(personaFavoritesCollection()).where('uid', '==', uid).get()
    const favIds = new Set(favs.docs.map(d => d.data().personaId as string))
    res.json({ personas: personas.map(p => toPublicPersona(withSeedGallery(p), favIds.has(p.id))) })
  } catch (err) {
    console.error('[personas]', err)
    res.status(500).json({ error: 'Could not load personas' })
  }
}

export async function getPersonaHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    const persona = await loadAvailable(String(req.params.id))
    if (!persona) { res.status(404).json({ error: 'Persona not found' }); return }
    const fav = await db.collection(personaFavoritesCollection()).doc(favoriteId(uid, persona.id)).get()
    res.json({ persona: toPublicPersona(withSeedGallery(persona), !!fav.exists) })
  } catch (err) {
    console.error('[personas]', err)
    res.status(500).json({ error: 'Could not load persona' })
  }
}

export async function putFavoriteHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    const persona = await loadAvailable(String(req.params.id))
    if (!persona) { res.status(404).json({ error: 'Persona not found' }); return }
    await db.collection(personaFavoritesCollection()).doc(favoriteId(uid, persona.id)).set({
      uid, personaId: persona.id, createdAt: new Date().toISOString(),
    })
    res.json({ isFavorite: true })
  } catch (err) {
    console.error('[personas]', err)
    res.status(500).json({ error: 'Could not save favorite' })
  }
}

export async function deleteFavoriteHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  try {
    // No availability check: a user can always remove their own favorite, even after a persona is hidden.
    const id = String(req.params.id)
    if (!/^[a-z0-9-]+$/.test(id)) { res.status(404).json({ error: 'Persona not found' }); return }
    await db.collection(personaFavoritesCollection()).doc(favoriteId(uid, id)).delete()
    res.json({ isFavorite: false })
  } catch (err) {
    console.error('[personas]', err)
    res.status(500).json({ error: 'Could not remove favorite' })
  }
}


// The retired ratings protocol required a Firestore transcript. A vault
// conversation does not expose enough metadata to attest the persona or kind.
export async function recordPersonaConversationHandler(_req: Request, res: Response): Promise<void> {
  res.status(410).json({ error: 'Legacy persona ratings are no longer available' })
}

personasRouter.get('/', firebaseAuth, listPersonasHandler)
// A separate selection keeps existing favorites and archived conversations intact.
export async function listCompanionsHandler(req: Request, res: Response): Promise<void> {
  try {
    // Only clients that render attribution should receive licensed galleries.
    const expanded = req.query.gallery === '1'
    const cards = [...storedProfiles().values()]
      .filter(p => available(p) && !p.ageGate)
      .map(p => companionCard(withSeedGallery(p)))
      .map(card => !expanded && card.credits?.length
        ? { ...card, images: [], avatarURL: undefined, thumbnail: undefined, credits: undefined }
        : card)
    res.json(cards)
  } catch {
    res.status(500).json({ error: 'Could not load companions' })
  }
}
personasRouter.post('/directory', firebaseAuth, async (req, res) => {
  res.setHeader('Cache-Control', 'private, no-store')
  const input = directoryRequest.safeParse(req.body)
  if (!input.success) { res.status(400).json({ error: 'Invalid directory request' }); return }
  try { res.json(await directoryPage(input.data)) }
  catch { res.status(503).json({ error: 'Directory temporarily unavailable' }) }
})
personasRouter.get('/companions', firebaseAuth, listCompanionsHandler)
personasRouter.get('/:id', firebaseAuth, getPersonaHandler)
personasRouter.put('/:id/favorite', firebaseAuth, putFavoriteHandler)
personasRouter.delete('/:id/favorite', firebaseAuth, deleteFavoriteHandler)
personasRouter.put('/:id/conversations/:chatId', firebaseAuth, recordPersonaConversationHandler)
