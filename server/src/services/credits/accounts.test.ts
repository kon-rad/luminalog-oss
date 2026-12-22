import { describe, it, expect, beforeEach } from 'vitest'
import { MemoryFirestore, asFirestore } from '../../test/memoryFirestore'
import {
  addMonthMs, applyGrant, charge, ensureCurrentPeriod, getAccount, legacyUsedTodayMicroUsd,
  periodGrantId, utcDayKey,
} from './accounts'

const DAY = 24 * 60 * 60 * 1000
const T0 = Date.UTC(2026, 11, 15, 12, 0, 0) // 2026-12-15 12:00 UTC
const PRO = 20_000_000
const PLUS = 60_000_000

let memory: MemoryFirestore
let fs: FirebaseFirestore.Firestore
beforeEach(() => { memory = new MemoryFirestore(); fs = asFirestore(memory) })

const account = () => memory.data('creditAccounts/u')!

describe('period arithmetic', () => {
  it('adds one calendar month in UTC', () => {
    expect(addMonthMs(Date.UTC(2026, 11, 15, 12))).toBe(Date.UTC(2027, 0, 15, 12))
    expect(addMonthMs(Date.UTC(2027, 0, 15))).toBe(Date.UTC(2027, 1, 15))
  })
  it('clamps to the last day of a shorter month', () => {
    expect(addMonthMs(Date.UTC(2027, 0, 31, 8))).toBe(Date.UTC(2027, 1, 28, 8))
    expect(addMonthMs(Date.UTC(2028, 0, 31))).toBe(Date.UTC(2028, 1, 29)) // leap year
  })
  it('keys the legacy cap on the UTC day', () => {
    expect(utcDayKey(Date.UTC(2026, 11, 15, 23, 59))).toBe('2026-12-15')
    expect(utcDayKey(Date.UTC(2026, 11, 16, 0, 0))).toBe('2026-12-16')
  })
})

describe('ensureCurrentPeriod', () => {
  it('creates the first period for an existing subscriber, with no webhook event', async () => {
    expect(await getAccount('u', fs)).toBeNull()
    const a = await ensureCurrentPeriod('u', 'pro', T0, fs)
    expect(a).toMatchObject({
      tier: 'pro', periodStartMs: T0, periodEndMs: addMonthMs(T0),
      allowanceMicroUsd: PRO, usedMicroUsd: 0, backgroundUsedMicroUsd: 0, catalogVersion: '2026-12-15.1',
    })
    expect(account()).toMatchObject({ tier: 'pro', allowanceMicroUsd: PRO, usedMicroUsd: 0 })
    expect(memory.data(`creditGrants/${periodGrantId('u', T0)}`)).toMatchObject({
      uid: 'u', tier: 'pro', allowanceMicroUsd: PRO, reason: 'monthly_rollover', eventId: null,
    })
  })

  it('reads once and writes nothing while the period is current', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    const writes = memory.writes
    const a = await ensureCurrentPeriod('u', 'pro', T0 + 10 * DAY, fs)
    expect(a.periodStartMs).toBe(T0)
    expect(memory.writes).toBe(writes)
  })

  it('rolls a finished period forward and resets what was used', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    await charge({ uid: 'u', microUsd: 5_000_000, origin: 'background', nowMs: T0 + DAY }, fs)
    const end = addMonthMs(T0)
    const a = await ensureCurrentPeriod('u', 'pro', end + DAY, fs)
    expect(a).toMatchObject({ periodStartMs: end, periodEndMs: addMonthMs(end), usedMicroUsd: 0, backgroundUsedMicroUsd: 0, allowanceMicroUsd: PRO })
    expect(memory.data(`creditGrants/${periodGrantId('u', end)}`)).toMatchObject({ reason: 'monthly_rollover' })
  })

  it('does not carry an unused allowance into the next period', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    const a = await ensureCurrentPeriod('u', 'pro', addMonthMs(T0) + 1, fs)
    expect(a.allowanceMicroUsd).toBe(PRO)
  })

  it('steps a month at a time, so an annual plan gets twelve monthly periods', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    // Five and a half months later, with no request in between.
    let start = T0
    for (let i = 0; i < 5; i++) start = addMonthMs(start)
    const a = await ensureCurrentPeriod('u', 'pro', start + 14 * DAY, fs)
    expect(a.periodStartMs).toBe(start)
    expect(a.periodEndMs).toBe(addMonthMs(start))
  })

  it('takes the tier from the entitlement when it rolls over (a downgrade lands here)', async () => {
    await ensureCurrentPeriod('u', 'pro_plus', T0, fs)
    // Mid-period the entitlement already says pro: nothing changes yet.
    expect((await ensureCurrentPeriod('u', 'pro', T0 + DAY, fs)).allowanceMicroUsd).toBe(PLUS)
    const a = await ensureCurrentPeriod('u', 'pro', addMonthMs(T0) + DAY, fs)
    expect(a).toMatchObject({ tier: 'pro', allowanceMicroUsd: PRO })
  })

  it('raises the allowance mid-period when the entitlement is a higher tier, keeping what was used', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    await charge({ uid: 'u', microUsd: 7_000_000, origin: 'user', nowMs: T0 + DAY }, fs)
    const a = await ensureCurrentPeriod('u', 'pro_plus', T0 + 2 * DAY, fs)
    expect(a).toMatchObject({ tier: 'pro_plus', allowanceMicroUsd: PLUS, usedMicroUsd: 7_000_000, periodStartMs: T0 })
  })

  it('restarts at the current time after a very long gap', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    const later = T0 + 5 * 365 * DAY
    const a = await ensureCurrentPeriod('u', 'pro', later, fs)
    expect(a.periodStartMs).toBe(later)
  })
})

describe('charge', () => {
  it('adds to the period and tracks the background share', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    expect(await charge({ uid: 'u', microUsd: 12_250, origin: 'user', nowMs: T0 }, fs)).toBe(true)
    expect(await charge({ uid: 'u', microUsd: 7_000, origin: 'background', nowMs: T0 }, fs)).toBe(true)
    expect(account()).toMatchObject({ usedMicroUsd: 19_250, backgroundUsedMicroUsd: 7_000 })
  })

  it('rounds a fractional amount up to a whole microUsd', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    await charge({ uid: 'u', microUsd: 0.2, origin: 'user', nowMs: T0 }, fs)
    expect(account().usedMicroUsd).toBe(1)
  })

  it('records an overshoot past the allowance instead of dropping it', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    await charge({ uid: 'u', microUsd: PRO - 10, origin: 'user', nowMs: T0 }, fs)
    await charge({ uid: 'u', microUsd: 500, origin: 'user', nowMs: T0 }, fs)
    expect(account().usedMicroUsd).toBe(PRO + 490)
  })

  it('never creates an account, and writes nothing for a zero amount', async () => {
    expect(await charge({ uid: 'nobody', microUsd: 100, origin: 'user', nowMs: T0 }, fs)).toBe(false)
    expect(memory.data('creditAccounts/nobody')).toBeUndefined()
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    const writes = memory.writes
    expect(await charge({ uid: 'u', microUsd: 0, origin: 'user', nowMs: T0 }, fs)).toBe(false)
    expect(memory.writes).toBe(writes)
  })

  it('counts legacy-cap calls per UTC day and starts again the next day', async () => {
    await ensureCurrentPeriod('u', 'pro', T0, fs)
    await charge({ uid: 'u', microUsd: 300, origin: 'user', legacy: true, nowMs: T0 }, fs)
    await charge({ uid: 'u', microUsd: 200, origin: 'user', legacy: true, nowMs: T0 + 1000 }, fs)
    await charge({ uid: 'u', microUsd: 50, origin: 'user', nowMs: T0 + 2000 }, fs) // not a legacy call
    let a = (await getAccount('u', fs))!
    expect(a).toMatchObject({ legacyDayKey: '2026-12-15', legacyDayMicroUsd: 500, usedMicroUsd: 550 })
    expect(legacyUsedTodayMicroUsd(a, T0)).toBe(500)
    expect(legacyUsedTodayMicroUsd(a, T0 + DAY)).toBe(0)
    await charge({ uid: 'u', microUsd: 40, origin: 'user', legacy: true, nowMs: T0 + DAY }, fs)
    a = (await getAccount('u', fs))!
    expect(a).toMatchObject({ legacyDayKey: '2026-12-16', legacyDayMicroUsd: 40 })
  })
})

describe('applyGrant', () => {
  const purchase = (over: Partial<Parameters<typeof applyGrant>[0]> = {}) =>
    applyGrant({ uid: 'u', tier: 'pro', reason: 'purchase', eventId: 'evt-1', atMs: T0, nowMs: T0 + 1000, ...over }, fs)

  it('a purchase starts a period at the purchase time', async () => {
    const r = await purchase()
    expect(r.applied).toBe(true)
    expect(account()).toMatchObject({ tier: 'pro', periodStartMs: T0, periodEndMs: addMonthMs(T0), allowanceMicroUsd: PRO, usedMicroUsd: 0 })
    expect(memory.data(`creditGrants/${periodGrantId('u', T0)}`)).toMatchObject({
      uid: 'u', tier: 'pro', allowanceMicroUsd: PRO, reason: 'purchase', eventId: 'evt-1',
    })
  })

  it('is idempotent: a replayed event changes nothing, even after usage', async () => {
    await purchase()
    await charge({ uid: 'u', microUsd: 9_000_000, origin: 'user', nowMs: T0 + DAY }, fs)
    const before = structuredClone({ ...account(), updatedAt: null })
    const writes = memory.writes
    const r = await purchase({ nowMs: T0 + 2 * DAY })
    expect(r.applied).toBe(false)
    expect(memory.writes).toBe(writes)
    expect({ ...account(), updatedAt: null }).toEqual(before)
    expect(memory.ids('creditGrants')).toHaveLength(1)
  })

  it('a purchase that lands just after the first request created the period does not reset it', async () => {
    // The gate created the period a few seconds after checkout; then the webhook arrives.
    await ensureCurrentPeriod('u', 'pro', T0 + 5000, fs)
    await charge({ uid: 'u', microUsd: 1_000, origin: 'user', nowMs: T0 + 6000 }, fs)
    const r = await purchase({ nowMs: T0 + 60_000 })
    expect(r.applied).toBe(false)
    expect(account()).toMatchObject({ periodStartMs: T0 + 5000, usedMicroUsd: 1_000 })
  })

  it('a renewal starts a fresh period with nothing used', async () => {
    await purchase()
    await charge({ uid: 'u', microUsd: 15_000_000, origin: 'user', nowMs: T0 + DAY }, fs)
    const renewAt = addMonthMs(T0) - 60_000 // the store renews just before our boundary
    const r = await applyGrant({ uid: 'u', tier: 'pro', reason: 'renewal', eventId: 'evt-2', atMs: renewAt, nowMs: renewAt + 500 }, fs)
    expect(r.applied).toBe(true)
    expect(account()).toMatchObject({ periodStartMs: renewAt, usedMicroUsd: 0, allowanceMicroUsd: PRO })
    expect(memory.data(`creditGrants/${periodGrantId('u', renewAt)}`)).toMatchObject({ reason: 'renewal', eventId: 'evt-2' })
  })

  it('a renewal for a period the account already rolled into changes nothing', async () => {
    await purchase()
    const end = addMonthMs(T0)
    await ensureCurrentPeriod('u', 'pro', end + 1000, fs) // lazy rollover got there first
    await charge({ uid: 'u', microUsd: 2_000, origin: 'user', nowMs: end + 2000 }, fs)
    const r = await applyGrant({ uid: 'u', tier: 'pro', reason: 'renewal', eventId: 'evt-2', atMs: end + 30_000, nowMs: end + 60_000 }, fs)
    expect(r.applied).toBe(false)
    expect(account()).toMatchObject({ periodStartMs: end, usedMicroUsd: 2_000 })
  })

  it('ignores a delayed event that is older than the current period', async () => {
    await purchase()
    const end = addMonthMs(T0)
    await applyGrant({ uid: 'u', tier: 'pro', reason: 'renewal', eventId: 'evt-2', atMs: end, nowMs: end + 1 }, fs)
    await charge({ uid: 'u', microUsd: 3_000, origin: 'user', nowMs: end + 10 }, fs)
    const r = await applyGrant({ uid: 'u', tier: 'pro', reason: 'purchase', eventId: 'evt-old', atMs: T0 - 40 * DAY, nowMs: end + 20 }, fs)
    expect(r.applied).toBe(false)
    expect(account()).toMatchObject({ periodStartMs: end, usedMicroUsd: 3_000 })
  })

  it('an upgrade keeps what was used and raises the allowance', async () => {
    await purchase()
    await charge({ uid: 'u', microUsd: 18_000_000, origin: 'user', nowMs: T0 + DAY }, fs)
    const r = await applyGrant({ uid: 'u', tier: 'pro_plus', reason: 'product_change', eventId: 'evt-up', atMs: T0 + 2 * DAY, nowMs: T0 + 2 * DAY }, fs)
    expect(r.applied).toBe(true)
    expect(account()).toMatchObject({ tier: 'pro_plus', periodStartMs: T0, allowanceMicroUsd: PLUS, usedMicroUsd: 18_000_000 })
    // 60,000,000 allowed, 18,000,000 used: 42,000,000 left, which is 4,200 credits.
    expect(account().allowanceMicroUsd - account().usedMicroUsd).toBe(42_000_000)
    // The original purchase grant is still there; the upgrade is its own document.
    expect(memory.ids('creditGrants')).toHaveLength(2)
    const again = await applyGrant({ uid: 'u', tier: 'pro_plus', reason: 'product_change', eventId: 'evt-up', atMs: T0 + 2 * DAY, nowMs: T0 + 3 * DAY }, fs)
    expect(again.applied).toBe(false)
  })

  it('a downgrade changes nothing until the period rolls over', async () => {
    await purchase({ tier: 'pro_plus' })
    const r = await applyGrant({ uid: 'u', tier: 'pro', reason: 'product_change', eventId: 'evt-down', atMs: T0 + DAY, nowMs: T0 + DAY }, fs)
    expect(r.applied).toBe(false)
    expect(account()).toMatchObject({ tier: 'pro_plus', allowanceMicroUsd: PLUS })
  })

  it('a refund sets the allowance to what was used, so nothing remains', async () => {
    await purchase()
    await charge({ uid: 'u', microUsd: 4_250_000, origin: 'user', nowMs: T0 + DAY }, fs)
    const r = await applyGrant({ uid: 'u', tier: 'pro', reason: 'refund', eventId: 'evt-refund', atMs: T0 + 2 * DAY, nowMs: T0 + 2 * DAY }, fs)
    expect(r.applied).toBe(true)
    expect(account()).toMatchObject({ allowanceMicroUsd: 4_250_000, usedMicroUsd: 4_250_000 })
    const again = await applyGrant({ uid: 'u', tier: 'pro', reason: 'refund', eventId: 'evt-refund', atMs: T0 + 2 * DAY, nowMs: T0 + 3 * DAY }, fs)
    expect(again.applied).toBe(false)
  })

  it('a refund after an overshoot does not raise the allowance', async () => {
    await purchase()
    await charge({ uid: 'u', microUsd: PRO + 900, origin: 'user', nowMs: T0 + DAY }, fs)
    await applyGrant({ uid: 'u', tier: 'pro', reason: 'refund', eventId: 'evt-refund', atMs: T0 + 2 * DAY, nowMs: T0 + 2 * DAY }, fs)
    expect(account().allowanceMicroUsd).toBe(PRO)
  })

  it('a refund with no account writes nothing', async () => {
    const r = await applyGrant({ uid: 'u', tier: 'pro', reason: 'refund', eventId: 'evt-refund', atMs: T0, nowMs: T0 }, fs)
    expect(r.applied).toBe(false)
    expect(memory.writes).toBe(0)
  })

  it('a purchase after a lapse starts a new period and clears the old usage', async () => {
    await purchase()
    await charge({ uid: 'u', microUsd: PRO, origin: 'user', nowMs: T0 + DAY }, fs)
    const back = T0 + 100 * DAY
    await applyGrant({ uid: 'u', tier: 'pro', reason: 'purchase', eventId: 'evt-back', atMs: back, nowMs: back + 10 }, fs)
    expect(account()).toMatchObject({ periodStartMs: back, usedMicroUsd: 0, allowanceMicroUsd: PRO })
  })
})
