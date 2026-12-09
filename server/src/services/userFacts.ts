// Pure logic for "What Argo knows" (user facts v2): validates the client's plaintext
// request, renders the prompt blocks, and parses the model's operations.
// Dependency-free so it is unit-testable without config or Firebase, like
// dailyMirror.ts. Spec: docs/superpowers/specs/2026-12-02-memory-facts-v2-crosslink-design.md
// (workspace root).

export const USER_FACT_CATEGORIES = [
  'person', 'place', 'work', 'interest', 'goal', 'identity', 'event',
] as const
export type UserFactCategory = typeof USER_FACT_CATEGORIES[number]

const LEGACY_CATEGORY_ALIASES: Record<string, UserFactCategory> = {
  struggle: 'event',
  lifeEvent: 'event',
  commitment: 'goal',
  preference: 'interest',
  value: 'identity',
}

export const EPISODE_SOURCE_KINDS = ['journal', 'voiceCall', 'textChat', 'lifeStory'] as const
export type EpisodeSourceKind = typeof EPISODE_SOURCE_KINDS[number]

export const MEMORY_KINDS = ['semantic', 'episodic'] as const
export type MemoryKind = typeof MEMORY_KINDS[number]

export const USER_FACTS_MAX_ENTRIES = 8
export const USER_FACTS_ENTRY_MAX_CHARS = 3000
export const USER_FACTS_LIFESTORY_MAX_CHARS = 6000
export const USER_FACTS_MAX_KNOWN = 150
export const USER_FACTS_MAX_REJECTED = 50
export const USER_FACTS_MAX_OPS = 30
export const USER_FACTS_MAX_EVIDENCE = 8
export const USER_FACTS_MAX_BEATS = 20
export const USER_FACT_SUBJECT_MAX_CHARS = 60
export const USER_FACT_STATEMENT_MAX_CHARS = 200
export const USER_FACT_DEFAULT_IMPORTANCE = 5

export interface EpisodeBeatHint {
  id: string
  text: string
  kind: string
}

export interface UserFactsEntry {
  id: string
  sourceKind?: EpisodeSourceKind
  date: string
  title: string
  text: string
  beats?: EpisodeBeatHint[]
  /** Source watermark from the client; required only when graph candidates are requested. */
  sourceRevision?: number
  /** Full current source digest; revision alone is not a freshness proof. */
  sourceDigest?: string
  /** Exact user-role passages provided by the client, never parsed from labels. */
  userPassages?: string[]
}

export interface KnownFact {
  ref: string
  category: UserFactCategory
  subject: string
  statement: string
  since: string | null
  userAuthored: boolean
}

export interface RejectedFact { category: UserFactCategory; statement: string }

export interface UserFactsRequest {
  entries: UserFactsEntry[]
  facts: KnownFact[]
  rejected: RejectedFact[]
  includeGraphCandidates?: true
}

export interface GraphMentionCandidate {
  id: string
  kind: 'person' | 'project' | 'place' | 'event' | 'other'
  surface: string
  excerpt: string
}

export interface GraphRelationshipCandidate {
  subjectID: string
  predicate: string
  objectID: string
  excerpt: string
  status: 'suggested'
}

export interface GraphCandidateRecord {
  version: 1
  sourceID: string
  sourceRevision: number
  sourceDigest: string
  mentions: GraphMentionCandidate[]
  relationships: GraphRelationshipCandidate[]
}

export type UserFactOp =
  | {
      op: 'add'
      category: UserFactCategory
      memoryKind: MemoryKind
      importance: number
      subject: string
      statement: string
      evidence: string[]
      beatIds?: string[]
    }
  | {
      op: 'update'
      ref: string
      statement: string
      importance?: number
      evidence: string[]
      beatIds?: string[]
    }
  | { op: 'confirm'; ref: string; evidence: string[]; beatIds?: string[] }
  | { op: 'invalidate'; ref: string; reason: string; evidence: string[] }

const DAY = /^\d{4}-\d{2}-\d{2}$/

function text(value: unknown, max: number): string {
  return typeof value === 'string' ? value.trim().slice(0, max).trim() : ''
}

function isCategory(value: unknown): value is UserFactCategory {
  return typeof value === 'string' && (USER_FACT_CATEGORIES as readonly string[]).includes(value)
}

/** Accepts canonical v2 categories plus v1 aliases for backward-compatible incoming requests. */
function normalizeIncomingCategory(value: unknown): UserFactCategory | null {
  if (isCategory(value)) return value
  if (typeof value === 'string' && value in LEGACY_CATEGORY_ALIASES) {
    return LEGACY_CATEGORY_ALIASES[value]
  }
  return null
}

function parseSourceKind(value: unknown): EpisodeSourceKind | undefined {
  if (typeof value === 'string' && (EPISODE_SOURCE_KINDS as readonly string[]).includes(value)) {
    return value as EpisodeSourceKind
  }
  return undefined
}

function parseMemoryKind(value: unknown): MemoryKind {
  return value === 'episodic' ? 'episodic' : 'semantic'
}

function clampImportance(value: unknown): number | undefined {
  if (typeof value !== 'number' || !Number.isFinite(value)) return undefined
  return Math.max(3, Math.min(10, Math.round(value)))
}

function records(value: unknown): Record<string, unknown>[] {
  return Array.isArray(value)
    ? value.filter((v): v is Record<string, unknown> => !!v && typeof v === 'object')
    : []
}

function parseBeats(value: unknown): EpisodeBeatHint[] | undefined {
  const list = records(value)
  if (list.length === 0) return undefined
  const beats: EpisodeBeatHint[] = []
  const seen = new Set<string>()
  for (const r of list) {
    if (beats.length >= USER_FACTS_MAX_BEATS) break
    const id = text(r.id, 40)
    const beatText = text(r.text, 160)
    const kind = text(r.kind, 24)
    if (!id || !beatText || !kind || seen.has(id)) continue
    seen.add(id)
    beats.push({ id, text: beatText, kind })
  }
  return beats.length > 0 ? beats : undefined
}

/**
 * Validates a request. Entries are the WORK: the client marks every entry it sent
 * as read, so a malformed, duplicate or excess entry is a 400, never a silent drop.
 * Known and rejected facts are CONTEXT: malformed items are dropped and the lists
 * are capped (the client sends them in priority order).
 */
export function parseUserFactsRequest(body: unknown): UserFactsRequest | { error: string } {
  const b = (body && typeof body === 'object' ? body : {}) as Record<string, unknown>
  const rawEntries = Array.isArray(b.entries) ? b.entries : []
  const includeGraphCandidates = b.includeGraphCandidates === true
  if (rawEntries.length === 0) return { error: 'No entries to read' }
  if (rawEntries.length > USER_FACTS_MAX_ENTRIES) return { error: 'Too many entries' }

  const entries: UserFactsEntry[] = []
  const ids = new Set<string>()
  for (const raw of rawEntries) {
    const r = (raw && typeof raw === 'object' ? raw : {}) as Record<string, unknown>
    const rawID = typeof r.id === 'string' ? r.id : ''
    const id = includeGraphCandidates ? rawID : text(rawID, 200)
    const date = text(r.date, 10)
    const sourceKind = parseSourceKind(r.sourceKind)
    const maxChars = sourceKind === 'lifeStory'
      ? USER_FACTS_LIFESTORY_MAX_CHARS
      : USER_FACTS_ENTRY_MAX_CHARS
    const entryText = text(r.text, maxChars)
    if (!id || !DAY.test(date) || !entryText || ids.has(id)) return { error: 'Invalid entry' }
    ids.add(id)
    const entry: UserFactsEntry = { id, date, title: text(r.title, 120), text: entryText }
    if (includeGraphCandidates) {
      const match = /^(journal|call|chat|lifeStory):(.+)$/u.exec(id)
      const expectedKind: Record<string, EpisodeSourceKind> = {
        journal: 'journal', call: 'voiceCall', chat: 'textChat', lifeStory: 'lifeStory',
      }
      if (!match || Buffer.byteLength(id, 'utf8') > 200 || id !== id.trim()
          || /[\p{Cc}/]/u.test(id) || sourceKind !== expectedKind[match[1]]) {
        return { error: 'Invalid graph source ID' }
      }
      if (!Number.isSafeInteger(r.sourceRevision) || (r.sourceRevision as number) < 0) {
        return { error: 'Invalid source revision' }
      }
      if (typeof r.sourceDigest !== 'string' || !/^[0-9a-f]{64}$/.test(r.sourceDigest)) {
        return { error: 'Invalid source digest' }
      }
      entry.sourceRevision = r.sourceRevision as number
      entry.sourceDigest = r.sourceDigest
      if (match[1] !== 'journal') {
        if (r.userPassages !== undefined && (!Array.isArray(r.userPassages) || r.userPassages.length > 256)) {
          return { error: 'Invalid graph evidence passages' }
        }
        const passages = (r.userPassages ?? []) as unknown[]
        if (passages.some(p => typeof p !== 'string' || !p.trim() || p.length > maxChars || !entryText.includes(p))
            || passages.reduce<number>((sum, p) => sum + (typeof p === 'string' ? p.length : 0), 0) > 16000) {
          return { error: 'Invalid graph evidence passages' }
        }
        entry.userPassages = passages as string[]
      }
    }
    if (sourceKind) entry.sourceKind = sourceKind
    const beats = parseBeats(r.beats)
    if (beats) entry.beats = beats
    entries.push(entry)
  }

  const facts: KnownFact[] = []
  const refs = new Set<string>()
  for (const r of records(b.facts)) {
    if (facts.length >= USER_FACTS_MAX_KNOWN) break
    const ref = text(r.ref, 20)
    const category = normalizeIncomingCategory(r.category)
    const statement = text(r.statement, USER_FACT_STATEMENT_MAX_CHARS)
    if (!ref || refs.has(ref) || !category || !statement) continue
    refs.add(ref)
    const since = text(r.since, 10)
    facts.push({
      ref,
      category,
      subject: text(r.subject, USER_FACT_SUBJECT_MAX_CHARS),
      statement,
      since: DAY.test(since) ? since : null,
      userAuthored: r.userAuthored === true,
    })
  }

  const rejected: RejectedFact[] = []
  for (const r of records(b.rejected)) {
    if (rejected.length >= USER_FACTS_MAX_REJECTED) break
    const category = normalizeIncomingCategory(r.category)
    const statement = text(r.statement, USER_FACT_STATEMENT_MAX_CHARS)
    if (!category || !statement) continue
    rejected.push({ category, statement })
  }

  return includeGraphCandidates ? { entries, facts, rejected, includeGraphCandidates: true } : { entries, facts, rejected }
}

/**
 * Returns only suggestions grounded in exact text sent in this batch. The client
 * must independently validate quotations against its current source revision
 * and genuine user-role passages before persisting them. IDs are scoped to a
 * single candidate record and are never graph identity or user decisions.
 */
export function parseGraphCandidateRecords(raw: string, entries: UserFactsEntry[]): GraphCandidateRecord[] {
  const match = raw.match(/\{[\s\S]*\}/)
  if (!match) return []
  let value: unknown
  try { value = JSON.parse(match[0]) } catch { return [] }
  const input = (value as { graphCandidates?: unknown } | null)?.graphCandidates
  const sources = new Map(entries.map(entry => [entry.id, entry]))
  const seen = new Set<string>()
  const output: GraphCandidateRecord[] = []
  const kinds = new Set(['person', 'project', 'place', 'event', 'other'])
  const idPattern = /^[A-Za-z0-9_-]{1,64}$/
  for (const group of records(input)) {
    const sourceID = typeof group.sourceID === 'string' ? group.sourceID : ''
    const source = sources.get(sourceID)
    if (!source || source.sourceRevision === undefined || !source.sourceDigest || seen.has(sourceID)) continue
    seen.add(sourceID)
    const passages = source.sourceKind === 'journal' ? [source.text] : (source.userPassages ?? [])
    const grounded = (excerpt: string) => passages.some(passage => passage.includes(excerpt))
    const mentions: GraphMentionCandidate[] = []
    const byID = new Map<string, GraphMentionCandidate>()
    for (const item of records(group.mentions)) {
      if (mentions.length >= 24) break
      const id = typeof item.id === 'string' ? item.id : ''
      const kind = typeof item.kind === 'string' ? item.kind : ''
      const surface = typeof item.surface === 'string' ? item.surface : ''
      const excerpt = typeof item.excerpt === 'string' ? item.excerpt : ''
      if (!idPattern.test(id) || byID.has(id) || !kinds.has(kind) || !surface.trim()
          || surface.length > 120 || !excerpt.trim() || excerpt.length > 500
          || !excerpt.includes(surface) || !grounded(excerpt)) continue
      const mention: GraphMentionCandidate = { id, kind: kind as GraphMentionCandidate['kind'], surface, excerpt }
      mentions.push(mention)
      byID.set(id, mention)
    }
    const relationships: GraphRelationshipCandidate[] = []
    for (const item of records(group.relationships)) {
      if (relationships.length >= 24) break
      const subjectID = typeof item.subjectID === 'string' ? item.subjectID : ''
      const objectID = typeof item.objectID === 'string' ? item.objectID : ''
      const predicate = typeof item.predicate === 'string' ? item.predicate.trim() : ''
      const excerpt = typeof item.excerpt === 'string' ? item.excerpt : ''
      const subject = byID.get(subjectID)
      const object = byID.get(objectID)
      if (!subject || !object || subjectID === objectID || !predicate || predicate.length > 80
          || !excerpt.trim() || excerpt.length > 500 || !grounded(excerpt)
          || !excerpt.includes(subject.surface) || !excerpt.includes(object.surface)) continue
      relationships.push({ subjectID, predicate, objectID, excerpt, status: 'suggested' })
    }
    if (mentions.length) output.push({ version: 1, sourceID, sourceRevision: source.sourceRevision,
      sourceDigest: source.sourceDigest, mentions, relationships })
  }
  return output
}

export function buildEntriesBlock(entries: UserFactsEntry[]): string {
  return entries
    .map(e => {
      const headerParts = [e.id, e.date]
      if (e.sourceKind && e.sourceKind !== 'journal') headerParts.push(e.sourceKind)
      if (e.title) headerParts.push(e.title)
      const header = `[${headerParts.join(' | ')}]`
      if (!e.beats || e.beats.length === 0) return `${header}\n${e.text}`
      const beatLines = e.beats.map(b => `- [${b.id} | ${b.kind}]: ${b.text}`).join('\n')
      return `${header}\n${e.text}\n\nCONCEPT MAP BEATS:\n${beatLines}`
    })
    .join('\n\n---\n\n')
}

export function buildKnownFactsBlock(facts: KnownFact[]): string {
  if (facts.length === 0) return '(none yet)'
  return facts
    .map(f => [
      f.ref, f.category, f.subject || '(no subject)', f.statement,
      ...(f.since ? [`since ${f.since}`] : []),
      ...(f.userAuthored ? ['written by the user'] : []),
    ].join(' | '))
    .join('\n')
}

export function buildRejectedBlock(rejected: RejectedFact[]): string {
  if (rejected.length === 0) return '(none)'
  return rejected.map(r => `- ${r.category}: ${r.statement}`).join('\n')
}

export interface ParseUserFactOpsContext {
  entryIds: ReadonlySet<string>
  refs: ReadonlySet<string>
  beatIdsByEntry?: ReadonlyMap<string, ReadonlySet<string>>
}

function filterBeatIds(
  raw: unknown,
  evidence: string[],
  beatIdsByEntry?: ReadonlyMap<string, ReadonlySet<string>>,
): string[] | undefined {
  if (!beatIdsByEntry || !Array.isArray(raw)) return undefined
  const allowed = new Set<string>()
  for (const id of evidence) {
    const set = beatIdsByEntry.get(id)
    if (set) {
      for (const beatId of set) allowed.add(beatId)
    }
  }
  if (allowed.size === 0) return undefined
  const filtered = [...new Set(raw.filter((b): b is string => typeof b === 'string' && allowed.has(b)))]
  return filtered.length > 0 ? filtered : undefined
}

/**
 * Parses the model's reply into validated ops, or null when there is no `ops`
 * array (the caller retries once). An op survives only when it cites at least one
 * entry of this batch, names a ref that was sent (for everything but `add`), and
 * is complete. Only the first op per ref counts. `{"ops":[]}` is a valid answer.
 */
export function parseUserFactOps(
  raw: string,
  ctx: ParseUserFactOpsContext,
): UserFactOp[] | null {
  const match = raw.match(/\{[\s\S]*\}/)
  if (!match) return null
  let data: unknown
  try { data = JSON.parse(match[0]) } catch { return null }
  const rawOps = (data as { ops?: unknown } | null)?.ops
  if (!Array.isArray(rawOps)) return null

  const ops: UserFactOp[] = []
  const touched = new Set<string>()
  for (const r of records(rawOps)) {
    if (ops.length >= USER_FACTS_MAX_OPS) break
    const cited = Array.isArray(r.evidence) ? r.evidence : []
    const evidence = [...new Set(cited.filter((e): e is string => typeof e === 'string' && ctx.entryIds.has(e)))]
      .slice(0, USER_FACTS_MAX_EVIDENCE)
    if (evidence.length === 0) continue

    if (r.op === 'add') {
      const subject = text(r.subject, USER_FACT_SUBJECT_MAX_CHARS)
      const statement = text(r.statement, USER_FACT_STATEMENT_MAX_CHARS)
      if (!isCategory(r.category) || !subject || !statement) continue
      const beatIds = filterBeatIds(r.beatIds, evidence, ctx.beatIdsByEntry)
      const op: UserFactOp = {
        op: 'add',
        category: r.category,
        memoryKind: parseMemoryKind(r.memoryKind),
        importance: clampImportance(r.importance) ?? USER_FACT_DEFAULT_IMPORTANCE,
        subject,
        statement,
        evidence,
      }
      if (beatIds) op.beatIds = beatIds
      ops.push(op)
      continue
    }

    const ref = text(r.ref, 20)
    if (!ctx.refs.has(ref) || touched.has(ref)) continue
    if (r.op === 'confirm') {
      const beatIds = filterBeatIds(r.beatIds, evidence, ctx.beatIdsByEntry)
      const op: UserFactOp = { op: 'confirm', ref, evidence }
      if (beatIds) op.beatIds = beatIds
      ops.push(op)
    } else if (r.op === 'update') {
      const statement = text(r.statement, USER_FACT_STATEMENT_MAX_CHARS)
      if (!statement) continue
      const importance = clampImportance(r.importance)
      const beatIds = filterBeatIds(r.beatIds, evidence, ctx.beatIdsByEntry)
      const op: UserFactOp = { op: 'update', ref, statement, evidence }
      if (importance !== undefined) op.importance = importance
      if (beatIds) op.beatIds = beatIds
      ops.push(op)
    } else if (r.op === 'invalidate') {
      ops.push({ op: 'invalidate', ref, reason: text(r.reason, USER_FACT_STATEMENT_MAX_CHARS), evidence })
    } else {
      continue
    }
    touched.add(ref)
  }
  return ops
}
