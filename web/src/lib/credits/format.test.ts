import { describe, expect, it } from 'vitest'
import { featureLabel, formatCredits, formatResetDate, tierName, usedPercent } from './format'

describe('allowance formatting', () => {
  it('formats credits with grouping and at most two decimals', () => {
    expect(formatCredits(1587.5)).toBe('1,587.5')
    expect(formatCredits(2000)).toBe('2,000')
    expect(formatCredits(1.224)).toBe('1.22')
    expect(formatCredits(-3)).toBe('0')
  })

  it('formats the reset date, or returns null when there is none', () => {
    // Midday UTC so the calendar day is the same in every test time zone.
    expect(formatResetDate(Date.UTC(2027, 0, 15, 12))).toBe('January 15, 2027')
    expect(formatResetDate(null)).toBeNull()
    expect(formatResetDate(undefined)).toBeNull()
    expect(formatResetDate(Number.NaN)).toBeNull()
  })

  it('clamps the meter', () => {
    expect(usedPercent(500, 2000)).toBe(25)
    expect(usedPercent(2500, 2000)).toBe(100)
    expect(usedPercent(-5, 2000)).toBe(0)
    expect(usedPercent(10, 0)).toBe(0)
  })

  it('labels known and unknown features', () => {
    expect(featureLabel('chat')).toBe('Chat')
    expect(featureLabel('daily_prompt')).toBe('Daily prompts')
    expect(featureLabel('some_new-thing')).toBe('Some new thing')
    expect(featureLabel('')).toBe('AI')
  })

  it('names tiers', () => {
    expect(tierName('pro')).toBe('Argo Pro')
    expect(tierName('pro_plus')).toBe('Argo Pro Plus')
    expect(tierName('free')).toBe('Free plan')
    expect(tierName(null)).toBe('Free plan')
  })
})
