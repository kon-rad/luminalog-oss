import seedCredits from './seedCredits.json'
import sizes from './seedGallerySizes.json'
import type { Persona } from './schema'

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

export function companionCard(p: Persona) {
  const { id, name, tagline, description, tags, kind, images, avatarURL, thumbnail, openingLine, ageGate } = p
  return { id, name, tagline, description, tags, kind, images: images ?? [], avatarURL, thumbnail, openingLine,
    ageGate, credits: creditsByID.get(id) ?? p.credits }
}
