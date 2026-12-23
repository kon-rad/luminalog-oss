import { z } from 'zod'
import { companionCard, withSeedGallery } from './companions'
import type { Persona } from './schema'
import { listCompanionPersonasFromDb } from './store'
import { popularity } from './popularity'

const ids = z.array(z.string().max(100)).max(5000)
export const directoryRequest = z.object({
  query: z.string().max(300).default(''),
  filter: z.enum(['All', 'Favorites', 'Fictional', 'Historical', 'Public figures', 'Literary']).default('All'),
  sort: z.enum(['A–Z', 'Most popular']).default('A–Z'),
  favorites: ids.default([]),
  seen: ids.default([]),
})

const fold = (s: string) => s.normalize('NFD').replace(/\p{M}/gu, '').toLowerCase()
const alphabet = new Intl.Collator('en', { sensitivity: 'base', numeric: true })
function buildCatalog(personas: readonly Persona[]) {
  return personas.filter(p => p.visible && !p.reviewRequired && !p.ageGate)
    .map(p => {
      const group = p.kind === 'original' ? 'Fictional' : p.kind === 'public_domain' ? 'Literary'
        : p.kind === 'historical' ? 'Historical' : 'Public figures'
      return { p, group, search: fold([p.name, p.tagline, p.description, group, ...p.tags].join(' ')) }
    }).sort((a, b) => alphabet.compare(a.p.name, b.p.name) || a.p.id.localeCompare(b.p.id))
}

let cachedSource: readonly Persona[] | undefined
let catalog: ReturnType<typeof buildCatalog> | undefined
export async function directoryPage(input: z.infer<typeof directoryRequest>) {
  const needle = fold(input.query.trim())
  const favorites = new Set(input.favorites)
  const seen = new Set(input.seen)
  const source = await listCompanionPersonasFromDb()
  if (!catalog || cachedSource !== source) {
    cachedSource = source
    catalog = buildCatalog(source)
  }
  const matches = catalog.filter(({ p, group, search }) =>
    (input.filter === 'All' || input.filter === group || (input.filter === 'Favorites' && favorites.has(p.id)))
    && search.includes(needle))
  // Excluding already displayed IDs avoids duplicates and gaps as rankings move.
  const remaining = matches.filter(({ p }) => !seen.has(p.id))
  if (input.sort === 'Most popular') {
    const scores = await popularity()
    remaining.sort((a, b) => (scores.get(b.p.id) ?? 0) - (scores.get(a.p.id) ?? 0))
  }
  return { total: matches.length, more: remaining.length > 50,
    people: remaining.slice(0, 50).map(({ p }) => ({ ...companionCard(withSeedGallery(p)), backstory: p.backstory })) }
}
