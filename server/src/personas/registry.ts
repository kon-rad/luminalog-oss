import { loadPersonas } from '../scripts/seedPersonas'
import type { Persona } from './schema'

// Visibility and review holds are part of the versioned release, not client input.
const seed = new Map(loadPersonas().map(p => [p.id, p]))
export function storedProfiles(): ReadonlyMap<string, Persona> { return seed }
