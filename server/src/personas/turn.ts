import { companions } from './companions'
import { db } from '../middleware/firebaseAuth'
import { cleanImportedPersona, personasCollection, type Persona } from './schema'
import type { ProfileFields } from '../services/profileContext'

/** Unknown, hidden or held-for-review personas look the same to callers. */
export async function loadAvailablePersona(personaId: unknown): Promise<Persona | undefined> {
  if (typeof personaId !== 'string' || !personaId) return undefined
  const original = companions.get(personaId)
  if (original) return original.visible && !original.reviewRequired ? original : undefined
  const snap = await db.collection(personasCollection()).doc(personaId).get()
  const persona = snap.exists ? (snap.data() as Persona) : undefined
  return persona && persona.visible && !persona.reviewRequired ? cleanImportedPersona(persona) : undefined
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
