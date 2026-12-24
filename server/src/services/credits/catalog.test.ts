import { describe, it, expect } from 'vitest'
import {
  BILLABLE_FEATURES, CATALOG_VERSION, IMAGE_USD_PER_CALL, MICRO_USD_PER_CREDIT, MULTIPLIER,
  MUSIC_USD_PER_CALL, TIER_ALLOWANCE_CREDITS, TIER_DEFINITIONS, VIDEO_USD_PER_CALL,
  allowanceMicroUsdFor, backgroundReserveMicroUsd, billableFeatureSpec, chargeMicroUsdForCost,
  creditsFromMicroUsd, microUsdFromCredits, resolveProviderCost, tierFromEntitlementIds, upgradeTierFor,
} from './catalog'

describe('catalog', () => {
  it('matches the shared contract', () => {
    expect(CATALOG_VERSION).toBe('2026-12-22.1')
    expect(MICRO_USD_PER_CREDIT).toBe(10_000)
    expect(MULTIPLIER).toBe(3.5)
    expect(TIER_ALLOWANCE_CREDITS).toEqual({ pro: 2000, pro_plus: 6000 })
    expect(TIER_DEFINITIONS.pro.monthlyAllowanceCredits).toBe(2000)
    expect(TIER_DEFINITIONS.pro_plus.monthlyAllowanceCredits).toBe(6000)
    expect(allowanceMicroUsdFor('pro')).toBe(20_000_000)
    expect(allowanceMicroUsdFor('pro_plus')).toBe(60_000_000)
    expect(billableFeatureSpec('companion_chat')?.unit).toBe('tokens')
    expect(billableFeatureSpec('companion_voice')?.unit).toBe('tokens')
    expect(billableFeatureSpec('companion_image')?.unit).toBe('images')
    expect(BILLABLE_FEATURES.music_generation.unit).toBe('music_tracks')
    expect(BILLABLE_FEATURES.video_generation.unit).toBe('video_seconds')
  })

  it('keeps 15% of the allowance for calls the user starts', () => {
    expect(creditsFromMicroUsd(backgroundReserveMicroUsd(allowanceMicroUsdFor('pro')))).toBe(300)
    expect(creditsFromMicroUsd(backgroundReserveMicroUsd(allowanceMicroUsdFor('pro_plus')))).toBe(900)
  })

  it('derives the tier from RevenueCat entitlement ids', () => {
    expect(tierFromEntitlementIds(['pro'])).toBe('pro')
    // Pro Plus products unlock both entitlements.
    expect(tierFromEntitlementIds(['pro', 'pro_plus'])).toBe('pro_plus')
    expect(tierFromEntitlementIds(['pro_plus'])).toBe('pro_plus')
    expect(tierFromEntitlementIds([])).toBe('free')
    expect(tierFromEntitlementIds(undefined)).toBe('free')
    expect(tierFromEntitlementIds('pro')).toBe('free')
  })

  it('offers Pro Plus as the upgrade from Pro only', () => {
    expect(upgradeTierFor('pro')).toBe('pro_plus')
    expect(upgradeTierFor('pro_plus')).toBeNull()
    expect(upgradeTierFor('free')).toBeNull()
  })
})

describe('charge rounding', () => {
  it('charges ceil(cost x 3.5 x 1,000,000) microUsd', () => {
    expect(chargeMicroUsdForCost(0.002)).toBe(7_000)
    expect(chargeMicroUsdForCost(0.0035)).toBe(12_250)
    expect(chargeMicroUsdForCost(1)).toBe(3_500_000)
  })

  it('rounds a fraction of a microUsd up, never down', () => {
    // 0.0000001 USD x 3.5 = 0.35 microUsd.
    expect(chargeMicroUsdForCost(0.0000001)).toBe(1)
    // 0.000001234 USD x 3.5 = 4.319 microUsd.
    expect(chargeMicroUsdForCost(0.000001234)).toBe(5)
  })

  it('does not add a microUsd for binary floating point noise', () => {
    // 0.1 + 0.2 is 0.30000000000000004 in floating point.
    expect(chargeMicroUsdForCost(0.1 + 0.2)).toBe(1_050_000)
    expect(chargeMicroUsdForCost(0.07)).toBe(245_000)
  })

  it('charges nothing for a missing, zero, negative or non-finite cost', () => {
    for (const cost of [null, undefined, 0, -1, NaN, Infinity]) {
      expect(chargeMicroUsdForCost(cost as any)).toBe(0)
    }
  })

  it('reports credits rounded to two decimals', () => {
    expect(creditsFromMicroUsd(12_250)).toBe(1.23)
    expect(creditsFromMicroUsd(4_125_000)).toBe(412.5)
    expect(creditsFromMicroUsd(20_000_000)).toBe(2000)
    expect(microUsdFromCredits(200)).toBe(2_000_000)
    expect(microUsdFromCredits(-1)).toBe(0)
  })
})

describe('provider cost', () => {
  const base = { model: null, reportedCostUsd: null, inputTokens: null, outputTokens: null }

  it('prefers the cost the provider reported, including a reported zero', () => {
    expect(resolveProviderCost({ ...base, model: 'deepseek-v4-1-flash-uncensored', reportedCostUsd: 0.004, inputTokens: 1, outputTokens: 1 }))
      .toEqual({ providerCostUsd: 0.004, costSource: 'reported' })
    expect(resolveProviderCost({ ...base, model: 'text-embedding-bge-m3', reportedCostUsd: 0 }))
      .toEqual({ providerCostUsd: 0, costSource: 'reported' })
  })

  it('estimates a chat call from tokens when no cost is reported', () => {
    const cost = resolveProviderCost({ ...base, model: 'deepseek-v4-1-flash-uncensored', inputTokens: 4000, outputTokens: 400 })
    expect(cost.costSource).toBe('estimated')
    expect(cost.providerCostUsd).toBeCloseTo((4000 * 0.33 + 400 * 1.32) / 1_000_000, 12)
  })

  it('estimates hosted speech per character and speech recognition per audio second', () => {
    expect(resolveProviderCost({ ...base, model: 'tts-kokoro', characters: 1_000_000 }))
      .toEqual({ providerCostUsd: 3.5, costSource: 'estimated' })
    const stt = resolveProviderCost({ ...base, model: 'openai/whisper-large-v3', audioSeconds: 60 })
    expect(stt.costSource).toBe('estimated')
    expect(stt.providerCostUsd).toBeCloseTo(0.006, 12)
  })

  it('estimates image generation/editing, embeddings, and extensible music/video rates', () => {
    expect(IMAGE_USD_PER_CALL['grok-imagine-edit']).toBeDefined()
    const solo = resolveProviderCost({ ...base, model: 'grok-imagine-edit', imageCount: 1, inputImageCount: 1 })
    expect(solo.costSource).toBe('estimated')
    expect(solo.providerCostUsd).toBeCloseTo(0.0323, 12)

    const withUser = resolveProviderCost({ ...base, model: 'grok-imagine-edit', imageCount: 1, inputImageCount: 2 })
    expect(withUser.costSource).toBe('estimated')
    expect(withUser.providerCostUsd).toBeCloseTo(0.0346, 12)

    const embed = resolveProviderCost({ ...base, model: 'text-embedding-bge-m3', inputTokens: 1_000_000 })
    expect(embed).toEqual({ providerCostUsd: 0.15, costSource: 'estimated' })

    // Extensible music & video rate cards work with zero core changes when registered.
    MUSIC_USD_PER_CALL['ace-step-test'] = { perTrackUsd: 0.04 }
    VIDEO_USD_PER_CALL['wan-video-test'] = { perSecondUsd: 0.05 }
    try {
      expect(resolveProviderCost({ ...base, model: 'ace-step-test', musicTracks: 2 }))
        .toEqual({ providerCostUsd: 0.08, costSource: 'estimated' })
      expect(resolveProviderCost({ ...base, model: 'wan-video-test', videoSeconds: 5 }))
        .toEqual({ providerCostUsd: 0.25, costSource: 'estimated' })
    } finally {
      delete MUSIC_USD_PER_CALL['ace-step-test']
      delete VIDEO_USD_PER_CALL['wan-video-test']
    }
  })

  it('marks the cost unknown, with nothing to charge, when there is no basis for one', () => {
    expect(resolveProviderCost({ ...base, model: 'some-new-model', inputTokens: 10, outputTokens: 10 }))
      .toEqual({ providerCostUsd: null, costSource: 'unknown' })
    expect(resolveProviderCost({ ...base, model: 'openai/whisper-large-v3' }))
      .toEqual({ providerCostUsd: null, costSource: 'unknown' })
    expect(chargeMicroUsdForCost(resolveProviderCost(base).providerCostUsd)).toBe(0)
  })
})
