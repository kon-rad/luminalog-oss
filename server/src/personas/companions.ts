import seedCredits from './seedCredits.json'
import sizes from './seedGallerySizes.json'
import type { Persona, PersonaCredit } from './schema'

// The production catalog predates the media seed. Resolve only known IDs
// after checking visibility and preserve any newer additions to the gallery.
const creditsByID = new Map<string, PersonaCredit[]>(Object.entries(seedCredits) as [string, PersonaCredit[]][])
const counts = new Map(Object.entries(sizes))

export function withSeedGallery<T extends Pick<Persona, 'id' | 'images' | 'avatarURL' | 'thumbnail' | 'credits'>>(p: T): T {
  const count = counts.get(p.id)
  const storedCredits = p.credits && p.credits.length > 0 ? p.credits : creditsByID.get(p.id)
  if (!count) return storedCredits ? { ...p, credits: storedCredits } : p
  const base = galleryBase(p.id)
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

export function companionCard(p: Persona) {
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


function galleryBase(id: string) {
  return 'https://augmi-ai-gen.s3.us-east-1.amazonaws.com/personas/' + id + '/'
}

// Match the phone's gallery order. Only numbered, first-party portraits may
// leave the catalog. An unsupported asset must never fall back to a different one.
export function imageGallery(p: Persona) {
  const gallery = withSeedGallery(p)
  const photos = [...new Set([gallery.avatarURL,...(gallery.images??[])].filter((url):url is string=>!!url))]
  const cap = ['original','historical','public_domain'].includes(p.kind) ? 5 : 20
  const prefix = galleryBase(p.id)
  return photos.slice(0,cap).map(url=>url.startsWith(prefix) && /^[1-9][0-9]*\.jpg$/.test(url.slice(prefix.length)) ? url : undefined)
}
