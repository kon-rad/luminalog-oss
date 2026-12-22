import { storedProfiles } from '../personas/registry'
import { companions, companionCard, directory, withSeedGallery } from '../personas/companions'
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
    const stored = [...storedProfiles().values()].filter(p => expanded || p.kind === 'historical')
    const reserved = storedProfiles()
    const bundled = expanded ? [...companions.values(), ...directory.values()] : [...companions.values()]
    const cards = bundled.filter(p => !reserved.has(p.id) && p.visible && !p.reviewRequired && !p.ageGate).map(companionCard)
    for (const p of stored) {
      if (available(p) && !p.ageGate && p.kind !== 'living') {
        cards.push(companionCard(withSeedGallery(cleanImportedPersona(p))))
      }
    }
    res.json(cards)
  } catch {
    res.status(500).json({ error: 'Could not load companions' })
  }
}
personasRouter.get('/companions', firebaseAuth, listCompanionsHandler)
personasRouter.get('/:id', firebaseAuth, getPersonaHandler)
personasRouter.put('/:id/favorite', firebaseAuth, putFavoriteHandler)
personasRouter.delete('/:id/favorite', firebaseAuth, deleteFavoriteHandler)
personasRouter.put('/:id/conversations/:chatId', firebaseAuth, recordPersonaConversationHandler)
