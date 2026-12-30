import { apiGet, type CreditsTier } from '@/lib/api/client'

// Typed browser client for the allowance endpoints, through the same-origin
// proxy routes (app/api/credits/**). The server owns every number here; this
// file only validates the shape before the UI trusts it.

/** `GET /v1/credits`. Credits are numbers rounded to two decimals. */
export interface CreditsSummary {
  tier: CreditsTier
  purchasedCredits?: number
  allowanceCredits: number
  usedCredits: number
  remainingCredits: number
  /** Used by requests the person started. */
  userUsedCredits: number
  /** Used by automatic processing. */
  backgroundUsedCredits: number
  backgroundReserveCredits: number
  /** Null on the free tier. */
  periodStartMs: number | null
  /** Null on the free tier. */
  resetsAtMs: number | null
  catalog: Partial<Record<'pro' | 'pro_plus', { allowanceCredits: number }>>
}

/** One row of `GET /v1/credits/usage`. Never carries prompt, reply or journal content. */
export interface CreditsUsageItem {
  id: string
  atMs: number
  feature: string
  origin: 'user' | 'background'
  credits: number
  model: string | null
}

export interface CreditsUsagePage {
  measuredPeriod?: { startMs:number; endMs:number; manual:number; automatic:number }
  items: CreditsUsageItem[]
  /** Pass as `before` for the next page, or null when there is none. */
  nextBefore: number | null
}

const isObject = (value: unknown): value is Record<string, unknown> => typeof value === 'object' && value !== null
const num = (value: unknown): number => (typeof value === 'number' && Number.isFinite(value) ? value : 0)
const numOrNull = (value: unknown): number | null => (typeof value === 'number' && Number.isFinite(value) ? value : null)

/** Returns null unless `raw` is a usable `/v1/credits` body. */
export function parseCreditsSummary(raw: unknown): CreditsSummary | null {
  if (!isObject(raw)) return null
  const tier = raw.tier
  if (tier !== 'free' && tier !== 'pro' && tier !== 'pro_plus') return null
  const catalog: CreditsSummary['catalog'] = {}
  if (isObject(raw.catalog)) {
    for (const key of ['pro', 'pro_plus'] as const) {
      const entry = raw.catalog[key]
      if (isObject(entry) && typeof entry.allowanceCredits === 'number') catalog[key] = { allowanceCredits: entry.allowanceCredits }
    }
  }
  return {
    tier,
    ...(typeof raw.purchasedCredits==='number' ? {purchasedCredits:num(raw.purchasedCredits)} : {}),
    allowanceCredits: num(raw.allowanceCredits),
    usedCredits: num(raw.usedCredits),
    remainingCredits: num(raw.remainingCredits),
    userUsedCredits: num(raw.userUsedCredits),
    backgroundUsedCredits: num(raw.backgroundUsedCredits),
    backgroundReserveCredits: num(raw.backgroundReserveCredits),
    periodStartMs: numOrNull(raw.periodStartMs),
    resetsAtMs: numOrNull(raw.resetsAtMs),
    catalog,
  }
}

/**
 * The signed-in account's allowance, or null when there is nothing to show.
 *
 * Never throws. A failed request, a 404 from a server that predates the
 * endpoint, or a body this client cannot read all resolve to null, and the
 * caller then renders nothing: the allowance display is an extra, and its
 * absence must never break or clutter a page.
 */
export async function fetchCredits(): Promise<CreditsSummary | null> {
  try {
    return parseCreditsSummary(await apiGet<unknown>('/api/credits'))
  } catch {
    return null
  }
}

/** A page of metered AI calls, newest first. Throws on failure so the list can offer a retry. */
export async function fetchCreditsUsage(opts: { limit?: number; before?: number } = {}): Promise<CreditsUsagePage> {
  const params = new URLSearchParams({ limit: String(opts.limit ?? 50) })
  if (opts.before != null) params.set('before', String(opts.before))
  const raw = await apiGet<unknown>(`/api/credits/usage?${params}`)
  const rows = isObject(raw) && Array.isArray(raw.items) ? raw.items : []
  const items: CreditsUsageItem[] = []
  for (const row of rows) {
    if (!isObject(row) || typeof row.id !== 'string' || typeof row.atMs !== 'number') continue
    items.push({
      id: row.id,
      atMs: row.atMs,
      feature: typeof row.feature === 'string' ? row.feature : 'other',
      origin: row.origin === 'background' ? 'background' : 'user',
      credits: num(row.credits),
      model: typeof row.model === 'string' && row.model ? row.model : null,
    })
  }
  const m = isObject(raw) ? raw.measuredPeriod : null
  const measuredPeriod = isObject(m) && [m.startMs,m.endMs,m.manual,m.automatic].every(Number.isFinite)
    ? {startMs:num(m.startMs),endMs:num(m.endMs),manual:num(m.manual),automatic:num(m.automatic)} : undefined
  return { items, measuredPeriod, nextBefore: isObject(raw) ? numOrNull(raw.nextBefore) : null }
}
