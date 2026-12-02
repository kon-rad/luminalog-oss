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
  if (rawEntries.length === 0) return { error: 'No entries to read' }
  if (rawEntries.length > USER_FACTS_MAX_ENTRIES) return { error: 'Too many entries' }

  const entries: UserFactsEntry[] = []
  const ids = new Set<string>()
  for (const raw of rawEntries) {
    const r = (raw && typeof raw === 'object' ? raw : {}) as Record<string, unknown>
    const id = text(r.id, 200)
    const date = text(r.date, 10)
    const sourceKind = parseSourceKind(r.sourceKind)
    const maxChars = sourceKind === 'lifeStory'
      ? USER_FACTS_LIFESTORY_MAX_CHARS
      : USER_FACTS_ENTRY_MAX_CHARS
    const entryText = text(r.text, maxChars)
    if (!id || !DAY.test(date) || !entryText || ids.has(id)) return { error: 'Invalid entry' }
    ids.add(id)
    const entry: UserFactsEntry = { id, date, title: text(r.title, 120), text: entryText }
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

  return { entries, facts, rejected }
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
