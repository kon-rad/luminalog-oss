import { companions, companionCard, directory, withSeedGallery } from '../personas/companions'
import { Router, Request, Response } from 'express'
import { firebaseAuth, db } from '../middleware/firebaseAuth'
import {
  personasCollection, personaFavoritesCollection, personaChatsCollection, PERSONA_COLLECTION_SUFFIX, cleanImportedPersona, toPublicPersona, PERSONA_CATEGORIES, type Persona,
} from '../personas/schema'

/**
 * Persona catalogue and favorites. Catalogue reads are Admin SDK reads of
 * `personas_dev`; the system prompt never leaves the server. Hidden and
 * review-held personas look like they do not exist.
 */
export const personasRouter = Router()

const available = (p: Persona | undefined): p is Persona => !!p && p.visible === true && p.reviewRequired !== true
const favoriteId = (uid: string, id: string) => `${uid}_${id}`

async function loadAvailable(id: string): Promise<Persona | undefined> {
  const snap = await db.collection(personasCollection()).doc(id).get()
  const p = snap.exists ? snap.data() as Persona : undefined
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
    const snap = await db.collection(personasCollection()).get()
    const personas = snap.docs
      .map(d => d.data() as Persona)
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


/** One receipt per conversation makes aggregate updates safe to retry. */
export async function recordPersonaConversationHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const id = String(req.params.id), chatId = String(req.params.chatId)
  if (!/^[a-z0-9-]+$/.test(id) || !/^[a-zA-Z0-9-]+$/.test(chatId)) { res.status(400).json({ error: 'Invalid identifier' }); return }
  const score = req.body?.rating
  if (score !== undefined && (!Number.isInteger(score) || score < 1 || score > 5)) { res.status(400).json({ error: 'Rating must be 1 to 5' }); return }
  try {
    const personaRef = db.collection(personasCollection()).doc(id)
    const chatRef = db.collection(personaChatsCollection()).doc(chatId)
    const receiptRef = db.collection(`personaConversationStats${PERSONA_COLLECTION_SUFFIX}`).doc(chatId)
    const outcome = await db.runTransaction(async tx => {
      const [personaDoc, chatDoc, receiptDoc] = await Promise.all([tx.get(personaRef), tx.get(chatRef), tx.get(receiptRef)])
      const persona = personaDoc.data() as Persona | undefined, chat = chatDoc.data(), receipt = receiptDoc.data()
      if (!available(persona)) return 'missing'
      if (!chat || chat.userId !== uid || chat.personaId !== id || (score !== undefined && chat.kind !== 'voice')) return 'forbidden'
      if (receipt && (receipt.uid !== uid || receipt.personaId !== id)) return 'forbidden'
      if (receipt?.rating !== undefined && score !== undefined && receipt.rating !== score) return 'rated'
      const stats = persona as Persona & { chatCount?: number; ratingCount?: number; ratingSum?: number }
      const patch: Record<string, number> = {}
      if (!receipt) patch.chatCount = (stats.chatCount ?? 0) + 1
      if (score !== undefined && receipt?.rating === undefined) {
        patch.ratingCount = (stats.ratingCount ?? 0) + 1
        patch.ratingSum = (stats.ratingSum ?? 0) + score
      }
      if (Object.keys(patch).length) tx.update(personaRef, patch)
      tx.set(receiptRef, { uid, personaId: id, ...(score !== undefined ? { rating: score } : {}) }, { merge: true })
      return 'ok'
    })
    if (outcome === 'missing') { res.status(404).json({ error: 'Persona not found' }); return }
    if (outcome === 'forbidden') { res.status(403).json({ error: 'Conversation unavailable' }); return }
    if (outcome === 'rated') { res.status(409).json({ error: 'Call already rated' }); return }
    res.json({ saved: true })
  } catch (err) {
    console.error('[persona stats]', err)
    res.status(500).json({ error: 'Could not save persona activity' })
  }
}

personasRouter.get('/', firebaseAuth, listPersonasHandler)
// A separate selection keeps existing favorites and archived conversations intact.
export async function listCompanionsHandler(req: Request, res: Response): Promise<void> {
  try {
    // Only clients that render attribution should receive licensed galleries.
    const expanded = req.query.gallery === '1'
    const collection = db.collection(personasCollection())
    const snapshot = await (expanded ? collection : collection.where('kind', '==', 'historical')).get()
    const stored = snapshot.docs.map(d => d.data() as Persona)
    const reserved = new Set(stored.map(p => p.id))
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
