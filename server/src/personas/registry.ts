import records from './master.json'
import { personaSchema, type Persona } from './schema'

const profiles = new Map<string, Persona>()
for (const record of records) {
  const result = personaSchema.safeParse(record)
  if (!result.success) throw new Error(record.id + ': ' + result.error.message)
  if (profiles.has(record.id)) throw new Error('Duplicate persona: ' + record.id)
  profiles.set(record.id, result.data)
}

export function storedProfiles(): ReadonlyMap<string, Persona> { return profiles }
