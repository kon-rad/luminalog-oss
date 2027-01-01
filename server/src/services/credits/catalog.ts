// The allowance and billable-item catalog. It lives on the server and is
// versioned, so a price, allowance, or new billable feature (image generation,
// music generation, video, etc.) is an API release and never needs an app update.
//
// Ledger unit: integer microUsd of list value. One credit is 10,000 microUsd,
// which is USD 0.01. A call is charged at the provider's cost times MULTIPLIER,
// rounded up to a whole microUsd.

export type PaidTier = 'pro' | 'pro_plus'
export type Tier = 'free' | PaidTier

export const CATALOG_VERSION = '2026-12-27.1'
export const MICRO_USD_PER_CREDIT = 10_000
export const MULTIPLIER = 3.5
/** Share of the allowance kept for calls the user starts. Background calls stop above it. */
export const BACKGROUND_RESERVE_FRACTION = 0.15

export const PRO_ENTITLEMENT = 'pro'
export const PRO_PLUS_ENTITLEMENT = 'pro_plus'
export const PRO_PLUS_PRODUCT_IDS = ['com.luminalog.max.monthly'] as const

export const TIER_ALLOWANCE_CREDITS: Record<PaidTier, number> = { pro: 600, pro_plus: 2200 }

export interface TierDefinition {
  tier: Tier
  displayName: string
  monthlyAllowanceCredits: number
  monthlyPriceUsd: number | null
  yearlyPriceUsd: number | null
}

/** Canonical tier definitions shared by API responses, pricing copy, and docs. */
export const TIER_DEFINITIONS: Record<Tier, TierDefinition> = {
  free: {
    tier: 'free',
    displayName: 'Free',
    monthlyAllowanceCredits: 10,
    monthlyPriceUsd: 0,
    yearlyPriceUsd: 0,
  },
  pro: {
    tier: 'pro',
    displayName: 'Argo Pro',
    monthlyAllowanceCredits: TIER_ALLOWANCE_CREDITS.pro,
    monthlyPriceUsd: 8.99,
    yearlyPriceUsd: null,
  },
  pro_plus: {
    tier: 'pro_plus',
    displayName: 'Argo Max',
    monthlyAllowanceCredits: TIER_ALLOWANCE_CREDITS.pro_plus,
    monthlyPriceUsd: 24.99,
    yearlyPriceUsd: null,
  },
}

// ---------------------------------------------------------------------------
// Extensible billable usage catalog.
//
// To add a new billable AI capability (e.g. image generation, music generation,
// video generation):
//   1. Register its feature key in `BILLABLE_FEATURES` with its unit & category.
//   2. Add fallback provider rates to the matching rate-card map below (or rely
//      on provider-reported cost, which always takes precedence).
//   3. Mount `creditsGate({ feature: '<key>' })` on the route and call
//      `emitUsage(...)` / `observeUsage(...)` with the unit count or cost.
// ---------------------------------------------------------------------------

export type UsageUnit =
  | 'tokens'
  | 'characters'
  | 'audio_seconds'
  | 'images'
  | 'music_seconds'
  | 'music_tracks'
  | 'video_seconds'
  | 'quote'

export type BillableFeatureCategory =
  | 'text'
  | 'companion'
  | 'voice'
  | 'image'
  | 'music'
  | 'video'
  | 'rag'
  | 'other'

export interface BillableFeatureSpec {
  feature: string
  label: string
  unit: UsageUnit
  category: BillableFeatureCategory
  defaultOrigin: 'user' | 'background'
}

export const BILLABLE_FEATURES: Record<string, BillableFeatureSpec> = {
  chat: { feature: 'chat', label: 'Journal chat', unit: 'tokens', category: 'text', defaultOrigin: 'user' },
  companion_chat: { feature: 'companion_chat', label: 'Companion chat', unit: 'tokens', category: 'companion', defaultOrigin: 'user' },
  voice_turn: { feature: 'voice_turn', label: 'Voice call', unit: 'tokens', category: 'voice', defaultOrigin: 'user' },
  companion_voice: { feature: 'companion_voice', label: 'Companion voice call', unit: 'tokens', category: 'companion', defaultOrigin: 'user' },
  companion_video: { feature: 'companion_video', label: 'Premium persona video', unit: 'video_seconds', category: 'video', defaultOrigin: 'user' },
  voice_speech: { feature: 'voice_speech', label: 'Hosted voice speech', unit: 'characters', category: 'voice', defaultOrigin: 'user' },
  transcription: { feature: 'transcription', label: 'Audio transcription', unit: 'audio_seconds', category: 'voice', defaultOrigin: 'user' },
  handwriting: { feature: 'handwriting', label: 'Handwriting transcription', unit: 'tokens', category: 'text', defaultOrigin: 'user' },
  summary: { feature: 'summary', label: 'Entry summary', unit: 'tokens', category: 'text', defaultOrigin: 'background' },
  entry_ai: { feature: 'entry_ai', label: 'Entry insights', unit: 'tokens', category: 'text', defaultOrigin: 'background' },
  entry_map: { feature: 'entry_map', label: 'Entry map', unit: 'tokens', category: 'text', defaultOrigin: 'background' },
  daily_prompt: { feature: 'daily_prompt', label: 'Daily prompts', unit: 'tokens', category: 'text', defaultOrigin: 'background' },
  daily_report: { feature: 'daily_report', label: 'Daily report', unit: 'tokens', category: 'text', defaultOrigin: 'background' },
  daily_encouragements: { feature: 'daily_encouragements', label: 'Daily encouragements', unit: 'tokens', category: 'text', defaultOrigin: 'background' },
  daily_mirror: { feature: 'daily_mirror', label: 'Mirror echoes', unit: 'tokens', category: 'text', defaultOrigin: 'background' },
  user_facts: { feature: 'user_facts', label: 'Memory extraction', unit: 'tokens', category: 'text', defaultOrigin: 'background' },
  life_story: { feature: 'life_story', label: 'Life story edition', unit: 'tokens', category: 'text', defaultOrigin: 'user' },
  info_answer: { feature: 'info_answer', label: 'Info request draft', unit: 'tokens', category: 'text', defaultOrigin: 'user' },
  rag_index: { feature: 'rag_index', label: 'Semantic indexing', unit: 'tokens', category: 'rag', defaultOrigin: 'background' },
  rag_search: { feature: 'rag_search', label: 'Semantic search', unit: 'tokens', category: 'rag', defaultOrigin: 'user' },
  search_plan: { feature: 'search_plan', label: 'Search planner', unit: 'tokens', category: 'rag', defaultOrigin: 'user' },
  companion_image: { feature: 'companion_image', label: 'Companion image', unit: 'images', category: 'image', defaultOrigin: 'user' },
  // Reserved extensible slots for upcoming media generation features:
  image_generation: { feature: 'image_generation', label: 'Image generation', unit: 'images', category: 'image', defaultOrigin: 'user' },
  music_generation: { feature: 'music_generation', label: 'Music generation', unit: 'music_tracks', category: 'music', defaultOrigin: 'user' },
  video_generation: { feature: 'video_generation', label: 'Video generation', unit: 'video_seconds', category: 'video', defaultOrigin: 'user' },
}

export function billableFeatureSpec(feature: string | null | undefined): BillableFeatureSpec | null {
  if (!feature) return null
  return BILLABLE_FEATURES[feature] ?? null
}

export function isPaidTier(value: unknown): value is PaidTier {
  return value === 'pro' || value === 'pro_plus'
}

export function allowanceMicroUsdFor(tier: PaidTier): number {
  return TIER_ALLOWANCE_CREDITS[tier] * MICRO_USD_PER_CREDIT
}

export function backgroundReserveMicroUsd(allowanceMicroUsd: number): number {
  return Math.floor(Math.max(0, allowanceMicroUsd) * BACKGROUND_RESERVE_FRACTION)
}

/** The tier a set of RevenueCat entitlement ids unlocks. Max products carry both ids. */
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
// Rate cards, for calls where the provider reports no cost. Venice list prices
// read from its public models endpoint (2026-12-09 / 2026-12-15). A reported
// cost always wins; these are only the fallback, and a model missing here is
// recorded with an unknown cost and no charge.
// ---------------------------------------------------------------------------

export const CHAT_USD_PER_MILLION_TOKENS: Record<string, { input: number; output: number }> = {
  'deepseek-v4-1-flash-uncensored': { input: 0.165, output: 0.66 },
  'gemini-3-5-flash': { input: 1.55, output: 9.45 },
}

export const EMBEDDING_USD_PER_MILLION_TOKENS: Record<string, { input: number }> = {
  'text-embedding-bge-m3': { input: 0.15 },
  'intfloat/multilingual-e5-large-instruct': { input: 0.0125 },
}

/** Hosted Kokoro speech (`tts-kokoro`), per million characters of input text. */
export const TTS_KOKORO_USD_PER_MILLION_CHARS = 3.5
/** Hosted Whisper speech recognition, per second of audio. */
export const WHISPER_USD_PER_AUDIO_SECOND = 0.0001

export interface ImageRateCard {
  /** Base provider USD per generated or edited image. */
  baseUsd: number
  /** Reference input images included in `baseUsd` before `additionalInputImageUsd` applies. */
  includedInputImages?: number
  /** Provider USD per additional reference input image beyond `includedInputImages`. */
  additionalInputImageUsd?: number
}

/** Per-image / multi-image-edit fallback rates (Venice public models snapshot). */
export const IMAGE_USD_PER_CALL: Record<string, ImageRateCard> = {
  'z-image-turbo': { baseUsd: 0.01 },
  'firered-image-edit': { baseUsd: 0.04 },
  'grok-imagine-edit': { baseUsd: 0.03, includedInputImages: 0, additionalInputImageUsd: 0.0023 },
  'grok-imagine-image': { baseUsd: 0.03 },
  'seedream-v5-5-edit': { baseUsd: 0.0255, includedInputImages: 0, additionalInputImageUsd: 0.0102 },
  'flux-3-1-image-fast-edit': { baseUsd: 0.02 },
  'qwen-image-2-1-turbo-edit': { baseUsd: 0.02 },
  'nano-banana-2-edit': { baseUsd: 0.10, includedInputImages: 1, additionalInputImageUsd: 0.000644 },
}

export interface MusicRateCard {
  /** Provider USD per generated track (flat per generation). */
  perTrackUsd?: number
  /** Provider USD per generated second of audio. */
  perSecondUsd?: number
}

/** Extensible fallback rate card for hosted music generation models. */
export const MUSIC_USD_PER_CALL: Record<string, MusicRateCard> = {}

export interface VideoRateCard {
  /** Provider USD per generated second of video (quoted/reported cost still wins). */
  perSecondUsd?: number
}

/** Extensible fallback rate card for hosted video generation models. */
export const VIDEO_USD_PER_CALL: Record<string, VideoRateCard> = {}

export type CostSource = 'reported' | 'estimated' | 'unknown'

export interface CostInput {
  provider?: string
  cachedTokens?: number | null
  model: string | null
  reportedCostUsd: number | null
  inputTokens: number | null
  outputTokens: number | null
  characters?: number | null
  audioSeconds?: number | null
  imageCount?: number | null
  inputImageCount?: number | null
  musicTracks?: number | null
  musicSeconds?: number | null
  videoSeconds?: number | null
}

const valid = (v: number | null | undefined): v is number => typeof v === 'number' && Number.isFinite(v) && v >= 0

/** The provider's cost for one call: reported when present, else the rate card, else unknown. */
export function resolveProviderCost(input: CostInput): { providerCostUsd: number | null; costSource: CostSource } {
  if (valid(input.reportedCostUsd)) return { providerCostUsd: input.reportedCostUsd, costSource: 'reported' }
  if (input.provider && input.provider !== 'venice') return { providerCostUsd: null, costSource: 'unknown' }
  const model = input.model ?? ''
  if (model === 'tts-kokoro' && valid(input.characters)) {
    return { providerCostUsd: (input.characters * TTS_KOKORO_USD_PER_MILLION_CHARS) / 1_000_000, costSource: 'estimated' }
  }
  if (/whisper/i.test(model) && valid(input.audioSeconds)) {
    return { providerCostUsd: input.audioSeconds * WHISPER_USD_PER_AUDIO_SECOND, costSource: 'estimated' }
  }
  const imageRate = IMAGE_USD_PER_CALL[model]
  if (imageRate && valid(input.imageCount) && input.imageCount > 0) {
    const included = imageRate.includedInputImages ?? 0
    const extraInputs = Math.max(0, (valid(input.inputImageCount) ? input.inputImageCount : 0) - included)
    const perImage = imageRate.baseUsd + extraInputs * (imageRate.additionalInputImageUsd ?? 0)
    return { providerCostUsd: input.imageCount * perImage, costSource: 'estimated' }
  }
  const musicRate = MUSIC_USD_PER_CALL[model]
  if (musicRate) {
    if (valid(musicRate.perSecondUsd) && valid(input.musicSeconds) && input.musicSeconds > 0) {
      return { providerCostUsd: input.musicSeconds * musicRate.perSecondUsd, costSource: 'estimated' }
    }
    if (valid(musicRate.perTrackUsd) && valid(input.musicTracks) && input.musicTracks > 0) {
      return { providerCostUsd: input.musicTracks * musicRate.perTrackUsd, costSource: 'estimated' }
    }
  }
  const videoRate = VIDEO_USD_PER_CALL[model]
  if (videoRate && valid(videoRate.perSecondUsd) && valid(input.videoSeconds) && input.videoSeconds > 0) {
    return { providerCostUsd: input.videoSeconds * videoRate.perSecondUsd, costSource: 'estimated' }
  }
  const embedRate = EMBEDDING_USD_PER_MILLION_TOKENS[model]
  if (embedRate && valid(input.inputTokens)) {
    return { providerCostUsd: (input.inputTokens * embedRate.input) / 1_000_000, costSource: 'estimated' }
  }
  const rate = CHAT_USD_PER_MILLION_TOKENS[model]
  if (rate && valid(input.inputTokens) && valid(input.outputTokens)) {
    const cacheRate = model === 'deepseek-v4-1-flash-uncensored' ? 0.004125 : model === 'gemini-3-5-flash' ? 0.155 : rate.input
    const cached = valid(input.cachedTokens) ? Math.min(input.inputTokens,input.cachedTokens) : 0
    const usd = ((input.inputTokens-cached) * rate.input + cached * cacheRate + input.outputTokens * rate.output) / 1_000_000
    return { providerCostUsd: usd, costSource: 'estimated' }
  }
  return { providerCostUsd: null, costSource: 'unknown' }
}
