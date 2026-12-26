import { randomBytes } from 'node:crypto'
import type { UsageRecord } from '../usageLog'
import { charge } from './accounts'
import {
  billableFeatureSpec, chargeMicroUsdForCost, resolveProviderCost, type CostSource, type UsageUnit,
} from './catalog'

// ---------------------------------------------------------------------------
// Durable usage records. Each hosted provider call becomes one `usageEvents`
// document, and a call Argo paid for on a subscriber's behalf is added to that
// subscriber's account.
//
// A usage document holds accounting data only: who, when, which route and
// feature, the model, token counts and cost. It never holds a prompt, a reply
// or any journal content.
// ---------------------------------------------------------------------------

export const USAGE_COLLECTION = 'usageEvents'

const MAX_MS = 9_999_999_999_999

/**
 * `{uid}_{inverted time}_{random}`. The inverted, zero-padded time makes the
 * natural document-id order newest first within one user, so the usage list
 * reads a page with a plain id range and needs no composite index.
 */
export function usageEventId(uid: string, atMs: number): string {
  const inverted = String(MAX_MS - Math.min(Math.max(0, Math.trunc(atMs)), MAX_MS)).padStart(13, '0')
  return `${uid}_${inverted}_${randomBytes(6).toString('hex')}`
}

/**
 * Document-id bounds for one user's events, newest first. With `beforeMs`, only
 * events strictly older than it are in range.
 */
export function usageEventIdRange(uid: string, beforeMs?: number): { from: string; to: string } {
  const from = beforeMs === undefined
    ? `${uid}_`
    : `${uid}_${String(MAX_MS - Math.min(Math.max(0, Math.trunc(beforeMs)), MAX_MS) + 1).padStart(13, '0')}_`
  // ':' sorts directly after '9', so the range ends after the last time digit.
  return { from, to: `${uid}_:` }
}

export interface UsageEventDoc {
  uid: string
  atMs: number
  route: string
  feature: string
  unit: UsageUnit | null
  personaId: string | null
  origin: 'user' | 'background'
  operationId: string | null
  provider: string
  model: string | null
  inputTokens: number | null
  outputTokens: number | null
  imageCount: number | null
  inputImageCount: number | null
  musicTracks: number | null
  musicSeconds: number | null
  videoSeconds: number | null
  providerCostUsd: number | null
  costSource: CostSource
  payer: 'argo' | 'user_key'
  chargedMicroUsd: number
  tier: 'free' | 'pro' | 'pro_plus' | null
}

export function usageEventFromRecord(record: UsageRecord): UsageEventDoc {
  const { context } = record
  const payer = context.payer ?? 'argo'
  const feature = context.feature ?? 'other'
  const cost = record.failed
    ? { providerCostUsd: null, costSource: 'unknown' as CostSource }
    : resolveProviderCost(record)
  // Only a call Argo paid for, admitted by the gate for a subscriber, is charged.
  // A request made with the caller's own key is never charged.
  const chargedMicroUsd = payer === 'argo' && context.charge === true ? chargeMicroUsdForCost(cost.providerCostUsd) : 0
  return {
    uid: context.uid,
    atMs: record.atMs,
    route: context.route,
    feature,
    unit: billableFeatureSpec(feature)?.unit ?? null,
    personaId: typeof context.personaId === 'string' && context.personaId ? context.personaId : null,
    origin: context.origin ?? 'user',
    operationId: context.operationId ?? null,
    provider: record.provider,
    model: record.model,
    inputTokens: record.inputTokens,
    outputTokens: record.outputTokens,
    imageCount: record.imageCount ?? null,
    inputImageCount: record.inputImageCount ?? null,
    musicTracks: record.musicTracks ?? null,
    musicSeconds: record.musicSeconds ?? null,
    videoSeconds: record.videoSeconds ?? null,
    providerCostUsd: cost.providerCostUsd,
    costSource: cost.costSource,
    payer,
    chargedMicroUsd,
    tier: context.tier ?? null,
  }
}

/**
 * Write the usage document and charge the account. Resolves in every case: a
 * Firestore failure is logged and swallowed, because metering must never fail
 * or delay the request it measures. Callers do not await it.
 */
export async function recordUsage(record: UsageRecord, database: FirebaseFirestore.Firestore): Promise<void> {
  let event: UsageEventDoc
  try {
    event = usageEventFromRecord(record)
  } catch (error) {
    console.error('[credits] usage record failed', error instanceof Error ? error.message : 'error')
    return
  }
  try {
    await database.collection(USAGE_COLLECTION).doc(usageEventId(event.uid, event.atMs)).set(event)
  } catch (error) {
    console.error('[credits] usage write failed', JSON.stringify({ uid: event.uid, route: event.route }), error instanceof Error ? error.message : 'error')
  }
  if (event.chargedMicroUsd <= 0) return
  try {
    await charge({
      uid: event.uid, microUsd: event.chargedMicroUsd, origin: event.origin,
      legacy: record.context.legacy === true, nowMs: record.atMs,
    }, database)
  } catch (error) {
    // The usage document above still records what should have been charged.
    console.error('[credits] charge failed', JSON.stringify({ uid: event.uid, microUsd: event.chargedMicroUsd }), error instanceof Error ? error.message : 'error')
  }
}
