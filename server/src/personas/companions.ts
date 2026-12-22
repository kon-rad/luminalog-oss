import { z } from 'zod'
import records from './companions.json'
import { personaSchema, type Persona } from './schema'

const gallery = z.object({ galleryPrompts: z.array(z.string().min(40)).length(5) })
const originals = records.map(record => {
  gallery.parse(record)
  return personaSchema.parse(record)
})
export const companions = new Map(originals.map(p => [p.id, p]))
if (companions.size !== 50) throw new Error('Expected 50 unique companions')

export function companionCard(p: Persona) {
  const {
    id, name, tagline, description, tags, kind, gender,
    images, avatarURL, thumbnail, openingLine, voiceId, voiceProvider,
  } = p
  return {
    id, name, tagline, description, tags, kind, gender,
    images, avatarURL, thumbnail, openingLine, voiceId, voiceProvider,
  }
}
