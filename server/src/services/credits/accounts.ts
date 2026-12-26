import admin from 'firebase-admin'
import {
  CATALOG_VERSION, allowanceMicroUsdFor, isPaidTier, type PaidTier,
} from './catalog'

// ---------------------------------------------------------------------------
// Credit accounts: one Firestore document per subscriber, holding the current
// monthly period. Everything here runs in a Firestore transaction.
//
// Version 1 is check-then-charge. The gate reads the balance before a call and
// `charge` adds the real cost after it, with no reservation in between, so a
// few parallel calls can overshoot an allowance slightly. The overshoot is
// recorded on the account and is not carried into the next period.
//
// Periods are one calendar month (UTC), anchored on the first period. A period
// that has ended is rolled forward one month at a time on the next request,
// which is how an annual plan gets a monthly allowance without a scheduled job.
// ---------------------------------------------------------------------------

export const ACCOUNTS_COLLECTION = 'creditAccounts'
export const GRANTS_COLLECTION = 'creditGrants'

export type GrantReason = 'purchase' | 'renewal' | 'product_change' | 'monthly_rollover' | 'refund'
export type UsageOrigin = 'user' | 'background'

export interface CreditAccount {
  tier: PaidTier
  periodStartMs: number
  periodEndMs: number
  allowanceMicroUsd: number
  usedMicroUsd: number
  backgroundUsedMicroUsd: number
  legacyDayKey: string | null
  legacyDayMicroUsd: number
  catalogVersion: string
}

/**
 * A purchase or renewal that lands this close to the start of the period the
 * account is already in describes that same period, so it does not start a new
 * one. This covers the store's period boundary differing from ours by hours,
 * and a webhook that arrives just after the first request created the period.
 */
export const SAME_PERIOD_TOLERANCE_MS = 3 * 24 * 60 * 60 * 1000
/** Past this many missed periods the account is simply restarted at the current time. */
const MAX_ROLLOVER_STEPS = 36

const TIER_RANK: Record<PaidTier, number> = { pro: 1, pro_plus: 2 }

/** One calendar month later in UTC, with the day clamped to the target month's length. */
export function addMonthMs(ms: number): number {
  const d = new Date(ms)
  const day = d.getUTCDate()
  const target = new Date(Date.UTC(
    d.getUTCFullYear(), d.getUTCMonth() + 1, 1,
    d.getUTCHours(), d.getUTCMinutes(), d.getUTCSeconds(), d.getUTCMilliseconds(),
  ))
  const lastDay = new Date(Date.UTC(target.getUTCFullYear(), target.getUTCMonth() + 1, 0)).getUTCDate()
  target.setUTCDate(Math.min(day, lastDay))
  return target.getTime()
}

/** UTC calendar day, `YYYY-MM-DD`. The legacy daily cap resets on this key. */
export function utcDayKey(ms: number): string {
  return new Date(ms).toISOString().slice(0, 10)
}

const int = (v: unknown): number => (typeof v === 'number' && Number.isFinite(v) ? Math.max(0, Math.trunc(v)) : 0)

function parseAccount(data: Record<string, any> | undefined): CreditAccount | null {
  if (!data || !isPaidTier(data.tier)) return null
  if (typeof data.periodStartMs !== 'number' || typeof data.periodEndMs !== 'number') return null
  return {
    tier: data.tier,
    periodStartMs: data.periodStartMs,
    periodEndMs: data.periodEndMs,
    allowanceMicroUsd: int(data.allowanceMicroUsd),
    usedMicroUsd: int(data.usedMicroUsd),
    backgroundUsedMicroUsd: int(data.backgroundUsedMicroUsd),
    legacyDayKey: typeof data.legacyDayKey === 'string' ? data.legacyDayKey : null,
    legacyDayMicroUsd: int(data.legacyDayMicroUsd),
    catalogVersion: typeof data.catalogVersion === 'string' ? data.catalogVersion : CATALOG_VERSION,
  }
}

function newPeriod(tier: PaidTier, startMs: number, previous?: CreditAccount | null): CreditAccount {
  return {
    tier,
    periodStartMs: startMs,
    periodEndMs: addMonthMs(startMs),
    allowanceMicroUsd: allowanceMicroUsdFor(tier),
    usedMicroUsd: 0,
    backgroundUsedMicroUsd: 0,
    legacyDayKey: previous?.legacyDayKey ?? null,
    legacyDayMicroUsd: previous?.legacyDayMicroUsd ?? 0,
    catalogVersion: CATALOG_VERSION,
  }
}

/** The period that contains `nowMs`, stepping a finished period forward a month at a time. */
function rolledForward(account: CreditAccount, tier: PaidTier, nowMs: number): CreditAccount {
  let start = account.periodEndMs
  let end = addMonthMs(start)
  let steps = 1
  while (nowMs >= end && steps < MAX_ROLLOVER_STEPS) {
    start = end
    end = addMonthMs(start)
    steps++
  }
  if (nowMs >= end) return newPeriod(tier, nowMs, account)
  return { ...newPeriod(tier, start, account), periodEndMs: end }
}

function isUpgrade(account: CreditAccount, tier: PaidTier): boolean {
  return TIER_RANK[tier] > TIER_RANK[account.tier]
}

function upgraded(account: CreditAccount, tier: PaidTier): CreditAccount {
  return {
    ...account, tier,
    allowanceMicroUsd: Math.max(account.allowanceMicroUsd, allowanceMicroUsdFor(tier)),
    catalogVersion: CATALOG_VERSION,
  }
}

const accountRef = (database: FirebaseFirestore.Firestore, uid: string) =>
  database.collection(ACCOUNTS_COLLECTION).doc(uid)
const grantRef = (database: FirebaseFirestore.Firestore, id: string) =>
  database.collection(GRANTS_COLLECTION).doc(id)

/** `{uid}_{periodStartMs}`: the grant that opens a period. */
export function periodGrantId(uid: string, periodStartMs: number): string {
  return `${uid}_${periodStartMs}`
}
/** A change inside a period gets its own document, so the grant history is append-only. */
function adjustmentGrantId(uid: string, periodStartMs: number, reason: GrantReason, eventId: string | null): string {
  return `${uid}_${periodStartMs}_${reason}_${eventId ?? 'lazy'}`
}

function writeAccount(tx: FirebaseFirestore.Transaction, ref: FirebaseFirestore.DocumentReference, account: CreditAccount): void {
  tx.set(ref, { ...account, updatedAt: admin.firestore.FieldValue.serverTimestamp() })
}

function writeGrant(
  tx: FirebaseFirestore.Transaction, ref: FirebaseFirestore.DocumentReference,
  uid: string, account: CreditAccount, reason: GrantReason, eventId: string | null,
): void {
  tx.set(ref, {
    uid, tier: account.tier, allowanceMicroUsd: account.allowanceMicroUsd, reason, eventId,
    periodStartMs: account.periodStartMs,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
  })
}

export async function getAccount(
  uid: string, database: FirebaseFirestore.Firestore,
): Promise<CreditAccount | null> {
  const snap = await accountRef(database, uid).get()
  return parseAccount(snap.exists ? (snap.data() as any) : undefined)
}

/**
 * The subscriber's account, with a period that contains `nowMs`.
 *
 * Creates the first period when there is none (so an existing subscriber needs
 * no webhook event to get an allowance), rolls a finished period forward, and
 * raises the allowance when the entitlement is a higher tier than the account
 * records. The common case, a current period, costs one read and no write.
 */
export async function ensureCurrentPeriod(
  uid: string, tier: PaidTier, nowMs: number, database: FirebaseFirestore.Firestore,
): Promise<CreditAccount> {
  const current = await getAccount(uid, database)
  if (current && nowMs < current.periodEndMs && !isUpgrade(current, tier)) return current

  const ref = accountRef(database, uid)
  return database.runTransaction(async (tx) => {
    const snap = await tx.get(ref)
    const account = parseAccount(snap.exists ? (snap.data() as any) : undefined)
    if (!account || nowMs >= account.periodEndMs) {
      const next = account ? rolledForward(account, tier, nowMs) : newPeriod(tier, nowMs)
      writeAccount(tx, ref, next)
      writeGrant(tx, grantRef(database, periodGrantId(uid, next.periodStartMs)), uid, next, 'monthly_rollover', null)
      return next
    }
    if (isUpgrade(account, tier)) {
      const next = upgraded(account, tier)
      writeAccount(tx, ref, next)
      writeGrant(tx, grantRef(database, adjustmentGrantId(uid, next.periodStartMs, 'product_change', null)), uid, next, 'product_change', null)
      return next
    }
    return account
  })
}

export interface GrantInput {
  uid: string
  tier: PaidTier
  reason: Exclude<GrantReason, 'monthly_rollover'>
  /** The RevenueCat event id. */
  eventId: string
  /** When the purchase or renewal happened. */
  atMs: number
  nowMs: number
}

/**
 * Apply a subscription event to the account. Idempotent: every change writes a
 * grant document with a deterministic id, and an event whose grant document
 * already exists changes nothing.
 *
 * - purchase, renewal: start a new period at the event time with nothing used,
 *   unless the account is already in that period.
 * - product_change: an upgrade keeps what was used and raises the allowance. A
 *   downgrade changes nothing now; it takes effect when the period rolls over.
 * - refund: the allowance becomes what was used, so nothing remains.
 */
export async function applyGrant(
  input: GrantInput, database: FirebaseFirestore.Firestore,
): Promise<{ applied: boolean; account: CreditAccount | null }> {
  const { uid, tier, reason, eventId, nowMs } = input
  const atMs = Math.min(Number.isFinite(input.atMs) ? input.atMs : nowMs, nowMs)
  const ref = accountRef(database, uid)

  return database.runTransaction(async (tx) => {
    const snap = await tx.get(ref)
    const stored = parseAccount(snap.exists ? (snap.data() as any) : undefined)

    if (reason === 'purchase' || reason === 'renewal') {
      if (stored && atMs < stored.periodStartMs + SAME_PERIOD_TOLERANCE_MS) {
        // The event describes the period the account is already in, or an older one.
        const sameStart = atMs >= stored.periodStartMs - SAME_PERIOD_TOLERANCE_MS
        if (!sameStart || !isUpgrade(stored, tier)) return { applied: false, account: stored }
        const gRef = grantRef(database, adjustmentGrantId(uid, stored.periodStartMs, 'product_change', eventId))
        if ((await tx.get(gRef)).exists) return { applied: false, account: stored }
        const next = upgraded(stored, tier)
        writeAccount(tx, ref, next)
        writeGrant(tx, gRef, uid, next, 'product_change', eventId)
        return { applied: true, account: next }
      }
      const gRef = grantRef(database, periodGrantId(uid, atMs))
      if ((await tx.get(gRef)).exists) return { applied: false, account: stored }
      const next = newPeriod(tier, atMs, stored)
      writeAccount(tx, ref, next)
      writeGrant(tx, gRef, uid, next, reason, eventId)
      return { applied: true, account: next }
    }

    if (reason === 'product_change') {
      if (!stored) {
        const gRef = grantRef(database, periodGrantId(uid, nowMs))
        if ((await tx.get(gRef)).exists) return { applied: false, account: null }
        const next = newPeriod(tier, nowMs)
        writeAccount(tx, ref, next)
        writeGrant(tx, gRef, uid, next, reason, eventId)
        return { applied: true, account: next }
      }
      const current = nowMs >= stored.periodEndMs ? rolledForward(stored, stored.tier, nowMs) : stored
      if (!isUpgrade(current, tier)) return { applied: false, account: stored }
      const gRef = grantRef(database, adjustmentGrantId(uid, current.periodStartMs, reason, eventId))
      if ((await tx.get(gRef)).exists) return { applied: false, account: stored }
      const next = upgraded(current, tier)
      writeAccount(tx, ref, next)
      writeGrant(tx, gRef, uid, next, reason, eventId)
      return { applied: true, account: next }
    }

    // refund
    if (!stored || nowMs >= stored.periodEndMs) return { applied: false, account: stored }
    const gRef = grantRef(database, adjustmentGrantId(uid, stored.periodStartMs, reason, eventId))
    if ((await tx.get(gRef)).exists) return { applied: false, account: stored }
    const next = { ...stored, allowanceMicroUsd: Math.min(stored.allowanceMicroUsd, stored.usedMicroUsd) }
    writeAccount(tx, ref, next)
    writeGrant(tx, gRef, uid, next, reason, eventId)
    return { applied: true, account: next }
  })
}

export interface ChargeInput {
  uid: string
  microUsd: number
  origin: UsageOrigin
  /** The call was let through under the legacy daily cap, so it counts toward it. */
  legacy?: boolean
  nowMs: number
}

/**
 * Add a call's cost to the account. Returns false, and writes nothing, when the
 * user has no account or the amount is zero. Never creates an account.
 */
export async function charge(input: ChargeInput, database: FirebaseFirestore.Firestore): Promise<boolean> {
  const amount = Math.ceil(input.microUsd)
  if (!Number.isFinite(amount) || amount <= 0) return false
  const ref = accountRef(database, input.uid)
  return database.runTransaction(async (tx) => {
    const snap = await tx.get(ref)
    const account = parseAccount(snap.exists ? (snap.data() as any) : undefined)
    if (!account) return false
    const next: CreditAccount = { ...account, usedMicroUsd: account.usedMicroUsd + amount }
    if (input.origin === 'background') next.backgroundUsedMicroUsd = account.backgroundUsedMicroUsd + amount
    if (input.legacy) {
      const today = utcDayKey(input.nowMs)
      next.legacyDayMicroUsd = (account.legacyDayKey === today ? account.legacyDayMicroUsd : 0) + amount
      next.legacyDayKey = today
    }
    writeAccount(tx, ref, next)
    return true
  })
}

/** What the legacy daily cap has counted today. */
export function legacyUsedTodayMicroUsd(account: CreditAccount, nowMs: number): number {
  return account.legacyDayKey === utcDayKey(nowMs) ? account.legacyDayMicroUsd : 0
}
