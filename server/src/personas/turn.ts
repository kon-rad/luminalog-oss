import { companions, directory } from './companions'
import { db } from '../middleware/firebaseAuth'
import { cleanImportedPersona, personasCollection, type Persona } from './schema'
import type { ProfileFields } from '../services/profileContext'

/** Unknown, hidden or held-for-review personas look the same to callers. */
export async function loadAvailablePersona(personaId: unknown): Promise<Pick<Persona, 'id' | 'name' | 'kind' | 'systemPrompt'> | undefined> {
  if (typeof personaId !== 'string' || !personaId || personaId.includes('/')) return undefined
  const snap = await db.collection(personasCollection()).doc(personaId).get()
  // The same stored override (including a review hold) wins in the directory and on every turn.
  if (snap.exists) {
    const persona = snap.data() as Persona
    return persona.visible && !persona.reviewRequired && !persona.ageGate ? cleanImportedPersona(persona) : undefined
  }
  const original = companions.get(personaId) ?? directory.get(personaId)
  return original?.visible && !original.reviewRequired && !original.ageGate ? original : undefined
}

export interface PersonaShareFlags { shareMemories?: boolean; shareJournal?: boolean; shareBiography?: boolean }
export interface PersonaContextFields {
  name: string; bio: string; profile: ProfileFields
  journalContext: string; focalEntry?: string; todayContext?: string
  memoryContext?: string; recentThreads?: string
}

/** Flags default to true. Anything the user switched off is dropped server side as well as client side. */
export function applyShareFlags<T extends PersonaContextFields>(ctx: T, flags: PersonaShareFlags): T {
  const out = { ...ctx }
  if (flags.shareMemories === false) { out.memoryContext = undefined; out.recentThreads = undefined }
  if (flags.shareJournal === false) { out.journalContext = ''; out.focalEntry = undefined; out.todayContext = undefined }
  if (flags.shareBiography === false) { out.bio = ''; out.profile = {}; out.name = '' }
  return out
}
