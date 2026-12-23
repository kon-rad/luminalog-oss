import { z } from 'zod'

/** Suffix that keeps persona data out of production collections. Remove it only when the feature ships. */
export const PERSONA_COLLECTION_SUFFIX = process.env.PERSONA_COLLECTION_SUFFIX ?? '_dev'
export const personasCollection = () => `personas${PERSONA_COLLECTION_SUFFIX}`
export const personaChatsCollection = () => `personaChats${PERSONA_COLLECTION_SUFFIX}`
export const personaFavoritesCollection = () => `personaFavorites${PERSONA_COLLECTION_SUFFIX}`

export const PERSONA_CATEGORIES = [
  'Scientists and Thinkers',
  'Entrepreneurs and Leaders',
  'Mentors and Coaches',
  'Spiritual and Wellness',
  'Fictional Characters',
  'Companions',
  'Celebrities and Creators',
] as const

export const PERSONA_KINDS = ['historical', 'original', 'public_domain', 'living', 'public_figure'] as const

/** One persona document, `personas_dev/{id}`. `systemPrompt` never leaves the server. */
export const personaFields = z.object({
  id: z.string().regex(/^[a-z0-9-]+$/),
  name: z.string().min(1).max(80),
  tagline: z.string().min(1).max(120),
  backstory: z.array(z.string().min(30).max(1200)).length(5).optional(),
  description: z.string().min(20).max(800),
  category: z.enum(PERSONA_CATEGORIES),
  tags: z.array(z.string().max(40)).max(8),
  kind: z.enum(PERSONA_KINDS),
  gender: z.enum(['female', 'male', 'nonbinary']).optional(),
  isFictional: z.boolean(),
  ageGate: z.boolean(),
  systemPrompt: z.string().min(200).max(6000),
  openingLine: z.string().min(1).max(300),
  imagePrompt: z.string().min(40).max(1200).optional(),
  credits: z.array(z.object({title: z.string(), author: z.string(), source: z.string().url(), license: z.string(), licenseURL: z.string().url().optional()})).optional(),
  avatarURL: z.string().url().optional(),
  thumbnail: z.string().url().optional(),
  /** Profile photos, shown as a gallery on the detail page. The first is the avatar when avatarURL is unset. */
  images: z.array(z.string().url()).max(12).default([]),
  voiceId: z.string().min(1),
  voiceProvider: z.string().min(1),
  reviewRequired: z.boolean(),
  visible: z.boolean(),
  sortOrder: z.number().int(),
  version: z.number().int().min(1),
})
export const personaSchema = personaFields.superRefine((p, ctx) => {
  if ((p.kind === 'historical' || p.kind === 'living') && p.isFictional) ctx.addIssue({ code: 'custom', path: ['isFictional'], message: 'Real people are not fictional' })
})
export type Persona = z.infer<typeof personaSchema>

// Already-seeded documents keep their stable keys for favorites and chat history.
// Remove import branding from both the public card and model instructions.
export function cleanImportedPersona(p: Persona): Persona {
  if (!p.id.startsWith('wengf-')) return p
  return {
    ...p,
    tags: p.tags.filter(tag => tag.toLowerCase() !== 'wengf'),
    description: p.description.replace(/ A fictional AI companion character from the WenGF app\./gi, ''),
    systemPrompt: p.systemPrompt.replace(/ from the WenGF dating app/gi, ''),
  }
}

/** What clients may see: everything except the prompt. */
export type PublicPersona = Omit<Persona, 'systemPrompt'> & { isFavorite: boolean }
export const toPublicPersona = (p: Persona, isFavorite: boolean): PublicPersona => {
  const { systemPrompt: _omit, ...rest } = cleanImportedPersona(p)
  return { ...rest, isFavorite }
}
