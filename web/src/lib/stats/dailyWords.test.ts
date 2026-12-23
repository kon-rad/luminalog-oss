import { describe, it, expect } from 'vitest'
import {
  GOAL_WORDS,
  localDayKey,
  localYesterdayKey,
} from '@/lib/stats/dailyWords'

const TZ = 'America/Los_Angeles'

const pad = (n: number) => (n < 10 ? `0${n}` : `${n}`)

// A wall-clock instant in America/Los_Angeles. These tests use June dates
// (PDT = UTC-07:00), matching the shipping iOS test suite.
const la = (y: number, m: number, d: number, hour = 12): Date =>
  new Date(`${y}-${pad(m)}-${pad(d)}T${pad(hour)}:00:00-07:00`)

describe('GOAL_WORDS', () => {
  it('is 750 (matches iOS DailyGoal.wordTarget)', () => {
    expect(GOAL_WORDS).toBe(750)
  })
})

describe('localDayKey', () => {
  it('buckets by local day, not UTC day (Kiritimati UTC+14)', () => {
    // 2026-06-10T12:00Z is already 2026-06-11 in Pacific/Kiritimati (+14).
    const instant = new Date('2026-06-10T12:00:00Z')
    expect(localDayKey(instant, 'Pacific/Kiritimati')).toBe('2026-06-11')
    expect(localDayKey(instant, 'UTC')).toBe('2026-06-10')
  })

  it('11 PM June 9 in LA is still June 9 local though June 10 UTC', () => {
    const instant = la(2026, 6, 9, 23) // 2026-06-10T06:00Z
    expect(localDayKey(instant, 'UTC')).toBe('2026-06-10')
    expect(localDayKey(instant, TZ)).toBe('2026-06-09')
  })
})

describe('localYesterdayKey', () => {
  it('decrements the local calendar day', () => {
    expect(localYesterdayKey(la(2026, 6, 10), TZ)).toBe('2026-06-09')
  })

  it('rolls back across a month boundary', () => {
    expect(localYesterdayKey(la(2026, 6, 1), TZ)).toBe('2026-05-31')
  })

  it('is DST-safe across the spring-forward boundary', () => {
    // 2026-03-08 is a 23-hour day in LA (PST→PDT); day math must stay on parts.
    expect(localYesterdayKey(new Date('2026-03-08T18:00:00-07:00'), TZ)).toBe('2026-03-07')
    expect(localYesterdayKey(new Date('2026-03-09T18:00:00-07:00'), TZ)).toBe('2026-03-08')
  })

  it('handles a large positive offset (Kiritimati)', () => {
    const instant = new Date('2026-06-10T12:00:00Z') // local 2026-06-11
    expect(localYesterdayKey(instant, 'Pacific/Kiritimati')).toBe('2026-06-10')
  })
})
