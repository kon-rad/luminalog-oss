export type ProfileFact = {
  id: string
  statement: string
  subject: string
  category: string
  importance: number | null
  userAuthored: boolean
  confirmed: number
  evidence: string[]
  updated: number
  validFrom?: number
  validTo?: number
  superseded?: boolean
}

export const headings: Record<string, string> = {
  identity: 'Values and identity', goal: 'Goals and plans', work: 'Work and projects',
  person: 'People', place: 'Places', interest: 'Interests and routines', event: 'Moments and events',
}

export function portrait(facts: ProfileFact[], now = Date.now()) {
  const seen = new Set<string>()
  const counts = new Map<string, number>()
  let remaining = 750
  return facts.filter(f => !f.superseded && (f.validFrom ?? -Infinity) <= now &&
    (f.validTo ?? Infinity) > now && f.statement.trim() && f.importance != null)
    .sort((a, b) => Number(b.userAuthored) - Number(a.userAuthored) ||
      (b.importance ?? 0) - (a.importance ?? 0) || b.confirmed - a.confirmed || a.id.localeCompare(b.id))
    .filter(f => {
      const key = f.statement.trim().toLowerCase().replace(/\s+/g, ' ')
      const words = key.split(' ').length
      const count = counts.get(f.category) ?? 0
      if (seen.has(key) || count >= 5 || words > remaining) return false
      seen.add(key)
      counts.set(f.category, count + 1)
      remaining -= words
      return true
    })
}

// Same order and whole-statement budget as UserFactsMemory.aboutMe on iOS.
// The first pass keeps one statement per category before filling spare space.
export function compactProfile(facts: ProfileFact[], now = Date.now()) {
  const ranked = portrait(facts, now)
  const categories = new Set<string>()
  const first: ProfileFact[] = []
  const rest: ProfileFact[] = []
  for (const fact of ranked) {
    if (categories.has(fact.category)) rest.push(fact)
    else first.push(fact)
    categories.add(fact.category)
  }
  const encoder = new TextEncoder()
  let remaining = 1600
  return [...first, ...rest].filter(fact => {
    const cost = encoder.encode(fact.statement).length + 1
    if (cost > remaining) return false
    remaining -= cost
    return true
  })
}

// Retain query matches even when they fall outside the one-page summary.
export function contextFacts(facts: ProfileFact[], matches?: (f: ProfileFact) => number) {
  const now = Date.now()
  const ids = new Set(portrait(facts, now).map(f => f.id))
  const ranked = facts.filter(f => f.importance != null && (matches || f.importance >= 7))
    .map(f => ({ f, score: matches?.(f) ?? 0 }))
    .sort((a, b) => b.score - a.score || (b.f.importance ?? 0) - (a.f.importance ?? 0))
  const encoder = new TextEncoder()
  let remaining = 150
  return ranked.slice(0, 3).filter(({ f, score }) => {
    if (f.superseded || (f.validFrom ?? -Infinity) > now || (f.validTo ?? Infinity) <= now || !f.statement.trim()) return false
    if (score > 0) return true
    const cost = encoder.encode(f.statement).length + Number(remaining !== 150)
    if (!ids.has(f.id) || cost > remaining) return false
    remaining -= cost
    return true
  }).map(({ f }) => f)
}

export function factMetadata(data: Record<string, unknown>) {
  const aliases: Record<string, string> = { struggle: 'event', lifeEvent: 'event', commitment: 'goal', preference: 'interest', value: 'identity' }
  const raw = String(data.category ?? '')
  return {
    category: Object.hasOwn(headings, raw) ? raw : Object.hasOwn(aliases, raw) ? aliases[raw] : 'other',
    confirmed: Number(data.lastConfirmedAtMs ?? 0), updated: Number(data.updatedAtMs ?? 0),
    validFrom: typeof data.validFromMs === 'number' ? data.validFromMs : undefined,
    validTo: typeof data.validToMs === 'number' ? data.validToMs : undefined,
    superseded: data.supersededBy != null,
    evidence: Array.isArray(data.evidence) ? data.evidence.filter((e): e is string => typeof e === 'string') : [],
  }
}
