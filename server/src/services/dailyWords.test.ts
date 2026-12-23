import { describe, it, expect } from 'vitest'
import { nextStats, dayIndex, safeTimeZone, type GoalStats } from './dailyWords'

const TZ = 'America/Los_Angeles'
// 2026-06-19 10:00 PT (17:00Z) and the day before.
const day19 = new Date('2026-06-19T17:00:00Z')

const empty: GoalStats = {
  streakCount: 0,
  maxStreakCount: 0,
  lastEntryDate: null,
  totalWords: 0,
  goalDayDate: null,
  goalDayWords: 0,
}

describe('nextStats', () => {
  it('accumulates words for the same day without crossing the goal', () => {
    const next = nextStats(empty, 100, day19, TZ)
    expect(next.goalDayWords).toBe(100)
    expect(next.totalWords).toBe(100)
    expect(next.streakCount).toBe(0)
  })

})

describe('safeTimeZone', () => {
  it('passes through a valid IANA zone', () => {
    expect(safeTimeZone('America/Los_Angeles')).toBe('America/Los_Angeles')
  })
  it('falls back to UTC for empty/invalid zones', () => {
    expect(safeTimeZone(undefined)).toBe('UTC')
    expect(safeTimeZone('')).toBe('UTC')
    expect(safeTimeZone('Not/AZone')).toBe('UTC')
  })
})

describe('dayIndex', () => {
  it('does not throw on an invalid stored timezone (falls back to UTC)', () => {
    const d = new Date('2026-06-19T18:00:00Z')
    expect(() => dayIndex(d, 'Not/AZone')).not.toThrow()
    expect(dayIndex(d, 'Not/AZone')).toBe(dayIndex(d, 'UTC'))
  })

  it('gives the same integer for two instants on the same LA calendar day', () => {
    const morning = new Date('2026-06-19T16:00:00Z') // 09:00 PT
    const evening = new Date('2026-06-19T23:00:00Z') // 16:00 PT
    expect(dayIndex(morning, 'America/Los_Angeles')).toBe(
      dayIndex(evening, 'America/Los_Angeles'),
    )
  })

  it('gives adjacent integers for consecutive days', () => {
    const d1 = new Date('2026-06-19T18:00:00Z')
    const d2 = new Date('2026-06-20T18:00:00Z')
    expect(dayIndex(d2, 'UTC') - dayIndex(d1, 'UTC')).toBe(1)
  })
})
