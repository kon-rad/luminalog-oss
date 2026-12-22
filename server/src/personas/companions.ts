import { z } from 'zod'
import records from './companions.json'
import profiles from './directory.json'
import seedCredits from './seedCredits.json'
import sizes from './seedGallerySizes.json'
import { personaFields, personaSchema, validatePersonaVoice, type Persona, type PersonaCredit } from './schema'

const gallery = z.object({ galleryPrompts: z.array(z.string().min(40)).length(5) })
const originals = records.map(record => {
  gallery.parse(record)
  return personaSchema.parse(record)
})
export const companions = new Map(originals.map(p => [p.id, p]))
if (companions.size !== 50) throw new Error('Expected 50 unique companions')

const source = z.string().url().refine(url => new URL(url).protocol === 'https:')
const directoryProfile = personaFields.omit({ imagePrompt: true }).extend({
  kind: z.enum(['original', 'historical']),
  thumbnail: source,
  avatarURL: source,
  images: z.array(source).min(1).max(12),
  credits: z.array(z.object({
    title: z.string(), author: z.string(), source, license: z.string(), licenseURL: source.optional(),
  })).optional(),
}).strict().superRefine((p, ctx) => {
  if (p.kind === 'historical' && p.isFictional) {
    ctx.addIssue({ code: 'custom', path: ['isFictional'], message: 'Real people are not fictional' })
  }
  validatePersonaVoice(p, ctx)
})

export type DirectoryPersona = z.infer<typeof directoryProfile>

export const directory = new Map(profiles.map((item, index) => {
  const p = directoryProfile.parse({
    ...item, ageGate: false, reviewRequired: false, visible: true, version: 1, sortOrder: 100 + index,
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

const creditsByID = new Map<string, PersonaCredit[]>(Object.entries(seedCredits) as [string, PersonaCredit[]][])
const counts = new Map(Object.entries(sizes))

export function withSeedGallery<T extends Pick<Persona, 'id' | 'images' | 'avatarURL' | 'thumbnail' | 'credits'>>(p: T): T {
  const count = counts.get(p.id)
  const storedCredits = p.credits && p.credits.length > 0 ? p.credits : creditsByID.get(p.id)
  if (!count) return storedCredits ? { ...p, credits: storedCredits } : p
  const base = 'https://augmi-ai-gen.s3.us-east-1.amazonaws.com/personas/' + p.id + '/'
  const photos = Array.from({ length: count }, (_, i) => base + (i + 1) + '.jpg')
  const extras = (p.images ?? []).filter(url => url.startsWith(base))
  return {
    ...p,
    avatarURL: photos[0],
    thumbnail: base + 'thumb.jpg',
    images: [...new Set([...photos, ...extras])],
    ...(storedCredits ? { credits: storedCredits } : {}),
  }
}

export function companionCard(p: Persona | DirectoryPersona) {
  const {
    id, name, tagline, description, tags, kind, gender,
    images, avatarURL, thumbnail, openingLine, ageGate, voiceId, voiceProvider,
  } = p
  const credits = creditsByID.get(id) ?? (p.credits && p.credits.length > 0 ? p.credits : undefined)
  return {
    id, name, tagline, description, tags, kind, gender,
    images: images ?? [], avatarURL, thumbnail, openingLine,
    ageGate, voiceId, voiceProvider, credits,
  }
}
