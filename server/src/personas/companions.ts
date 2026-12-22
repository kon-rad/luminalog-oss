import { z } from 'zod'
import records from './companions.json'
import profiles from './directory.json'
import seedCredits from './seedCredits.json'
import sizes from './seedGallerySizes.json'
import { personaFields, personaSchema, type Persona } from './schema'

const gallery = z.object({ galleryPrompts: z.array(z.string().min(40)).length(5) })
const originals = records.map(record => {
  gallery.parse(record)
  return personaSchema.parse(record)
})
export const companions = new Map(originals.map(p => [p.id, p]))
if (companions.size !== 50) throw new Error('Expected 50 unique companions')


// These profiles are shipped with the API. Never infer gender or expose private
// drafts, source manifests or system prompts in a directory response.
const source = z.string().url().refine(url => new URL(url).protocol === 'https:')
const profile = personaFields.omit({ gender: true, imagePrompt: true }).extend({
  kind: z.enum(['original', 'historical']),
  thumbnail: source, avatarURL: source, images: z.array(source).min(1).max(12),
  credits: z.array(z.object({
    title: z.string(), author: z.string(), source, license: z.string(), licenseURL: source.optional(),
  })).optional(),
}).strict()

export const directory = new Map(profiles.map((item, index) => {
  const p = profile.parse({
    ...item, ageGate: false, reviewRequired: false, visible: true, version: 1, sortOrder: index,
  })
  if (companions.has(p.id) || Object.hasOwn(sizes, p.id) || p.images[0] !== p.avatarURL ||
      p.isFictional !== (p.kind === 'original') ||
      (p.kind === 'historical' && p.credits?.length !== p.images.length)) {
    throw new Error('Invalid directory profile: ' + p.id)
  }
  p.systemPrompt += p.isFictional
    ? '\nYou are fictional. Be honest that you are an AI companion if asked.'
    : '\nYou are an AI simulation. Never claim to be the real person or speak with divine authority. Distinguish imagined dialogue from documented quotations.'
  return [p.id, p] as const
}))
if (directory.size !== profiles.length) throw new Error('Duplicate profile ID')

// The production catalog predates the media seed. Resolve only known IDs
// after checking visibility and preserve any newer additions to the gallery.
const creditsByID = new Map(Object.entries(seedCredits))
const counts = new Map(Object.entries(sizes))
export function withSeedGallery(p: Persona): Persona {
  const count = counts.get(p.id)
  if (!count) return p
  const base = 'https://augmi-ai-gen.s3.us-east-1.amazonaws.com/personas/' + p.id + '/'
  const photos = Array.from({ length: count }, (_, i) => base + (i + 1) + '.jpg')
  const extras = (p.images ?? []).filter(url => url.startsWith(base))
  return { ...p, avatarURL: photos[0], thumbnail: base + 'thumb.jpg', images: [...new Set([...photos, ...extras])] }
}

export function companionCard(p: Persona | z.infer<typeof profile>) {
  const { id, name, tagline, description, tags, kind, images, avatarURL, thumbnail, openingLine, ageGate } = p
  return { id, name, tagline, description, tags, kind, images: images ?? [], avatarURL, thumbnail, openingLine,
    ageGate, credits: creditsByID.get(id) ?? ('credits' in p ? p.credits : undefined) }
}
