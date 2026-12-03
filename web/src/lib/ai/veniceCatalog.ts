import catalog from '../../../config/venice-models.json'

export interface VeniceModelOption { id: string; name: string; privacy?: string }
export const VENICE_CATALOG_DATE = catalog.updatedAt.slice(0, 10)
const bundled: readonly VeniceModelOption[] = catalog.models
const known = new Map(bundled.map(model => [model.id, model]))

/** A successful account catalog replaces the public snapshot, even if empty. */
export function veniceModelOptions(live?: readonly { id: string; privacy?: string }[]): readonly VeniceModelOption[] {
  if (live === undefined) return bundled
  const unique = new Map<string, VeniceModelOption>()
  for (const model of live) {
    if (!model.id || unique.has(model.id)) continue
    const entry = known.get(model.id)
    unique.set(model.id, { id: model.id, name: entry?.name ?? model.id, privacy: model.privacy ?? entry?.privacy })
  }
  return [...unique.values()].sort((a, b) => a.name.localeCompare(b.name, 'en'))
}
