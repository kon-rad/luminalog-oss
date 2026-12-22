// The allowance catalog. It lives on the server and is versioned, so a price or
// allowance change is an API release and never needs an app update.
//
// Ledger unit: integer microUsd of list value. One credit is 10,000 microUsd,
// which is USD 0.01. A call is charged at the provider's cost times MULTIPLIER,
// rounded up to a whole microUsd.

export type PaidTier = 'pro' | 'pro_plus'
export type Tier = 'free' | PaidTier

export const CATALOG_VERSION = '2026-12-15.1'
export const MICRO_USD_PER_CREDIT = 10_000
export const MULTIPLIER = 3.5
/** Share of the allowance kept for calls the user starts. Background calls stop above it. */
export const BACKGROUND_RESERVE_FRACTION = 0.15

export const PRO_ENTITLEMENT = 'pro'
export const PRO_PLUS_ENTITLEMENT = 'pro_plus'
export const PRO_PLUS_PRODUCT_IDS = ['com.luminalog.proplus.monthly', 'com.luminalog.proplus.yearly'] as const

export const TIER_ALLOWANCE_CREDITS: Record<PaidTier, number> = { pro: 2000, pro_plus: 6000 }

export function isPaidTier(value: unknown): value is PaidTier {
  return value === 'pro' || value === 'pro_plus'
}

export function allowanceMicroUsdFor(tier: PaidTier): number {
  return TIER_ALLOWANCE_CREDITS[tier] * MICRO_USD_PER_CREDIT
}

export function backgroundReserveMicroUsd(allowanceMicroUsd: number): number {
  return Math.floor(Math.max(0, allowanceMicroUsd) * BACKGROUND_RESERVE_FRACTION)
}

/** The tier a set of RevenueCat entitlement ids unlocks. Pro Plus products carry both ids. */
export function tierFromEntitlementIds(ids: unknown): Tier {
  if (!Array.isArray(ids)) return 'free'
  if (ids.includes(PRO_PLUS_ENTITLEMENT)) return 'pro_plus'
  if (ids.includes(PRO_ENTITLEMENT)) return 'pro'
  return 'free'
}

/** The tier a client can move up to, for the 402 body. */
export function upgradeTierFor(tier: Tier): PaidTier | null {
  return tier === 'pro' ? 'pro_plus' : null
}

/** Credits for an API response: a number rounded to two decimals. */
export function creditsFromMicroUsd(microUsd: number): number {
  if (!Number.isFinite(microUsd)) return 0
  return Math.round(microUsd / 100) / 100
}

export function microUsdFromCredits(credits: number): number {
  if (!Number.isFinite(credits) || credits <= 0) return 0
  return Math.round(credits * MICRO_USD_PER_CREDIT)
}

/** ceil(providerCostUsd x MULTIPLIER x 1,000,000), as an integer number of microUsd. */
export function chargeMicroUsdForCost(providerCostUsd: number | null | undefined): number {
  if (typeof providerCostUsd !== 'number' || !Number.isFinite(providerCostUsd) || providerCostUsd <= 0) return 0
  // Trim binary noise first, so 0.002 x 3.5 x 1e6 charges 7,000 and not 7,001.
  return Math.ceil(Number((providerCostUsd * MULTIPLIER * 1_000_000).toFixed(6)))
}

// ---------------------------------------------------------------------------
// Rate card, for calls where the provider reports no cost. Venice list prices
// read from its public models endpoint on 2026-12-15. A reported cost always
// wins; these are only the fallback, and a model missing here is recorded with
// an unknown cost and no charge.
// ---------------------------------------------------------------------------

export const CHAT_USD_PER_MILLION_TOKENS: Record<string, { input: number; output: number }> = {
  'deepseek-v4-1-flash-uncensored': { input: 0.33, output: 1.32 },
  'gemini-3-5-flash': { input: 1.55, output: 9.45 },
}
/** Hosted Kokoro speech (`tts-kokoro`), per million characters of input text. */
export const TTS_KOKORO_USD_PER_MILLION_CHARS = 3.5
/** Hosted Whisper speech recognition, per second of audio. */
export const WHISPER_USD_PER_AUDIO_SECOND = 0.0001

export type CostSource = 'reported' | 'estimated' | 'unknown'

export interface CostInput {
  model: string | null
  reportedCostUsd: number | null
  inputTokens: number | null
  outputTokens: number | null
  characters?: number | null
  audioSeconds?: number | null
}

const valid = (v: number | null | undefined): v is number => typeof v === 'number' && Number.isFinite(v) && v >= 0

/** The provider's cost for one call: reported when present, else the rate card, else unknown. */
export function resolveProviderCost(input: CostInput): { providerCostUsd: number | null; costSource: CostSource } {
  if (valid(input.reportedCostUsd)) return { providerCostUsd: input.reportedCostUsd, costSource: 'reported' }
  const model = input.model ?? ''
  if (model === 'tts-kokoro' && valid(input.characters)) {
    return { providerCostUsd: (input.characters * TTS_KOKORO_USD_PER_MILLION_CHARS) / 1_000_000, costSource: 'estimated' }
  }
  if (/whisper/i.test(model) && valid(input.audioSeconds)) {
    return { providerCostUsd: input.audioSeconds * WHISPER_USD_PER_AUDIO_SECOND, costSource: 'estimated' }
  }
  const rate = CHAT_USD_PER_MILLION_TOKENS[model]
  if (rate && (valid(input.inputTokens) || valid(input.outputTokens))) {
    const usd = ((input.inputTokens ?? 0) * rate.input + (input.outputTokens ?? 0) * rate.output) / 1_000_000
    return { providerCostUsd: usd, costSource: 'estimated' }
  }
  return { providerCostUsd: null, costSource: 'unknown' }
}
