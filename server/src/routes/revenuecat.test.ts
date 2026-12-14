import { vi, describe, it, expect, beforeEach } from 'vitest'

vi.mock('../config', () => ({
  config: { NODE_ENV: 'test', REVENUECAT_WEBHOOK_SECRET: 'rc_secret_test' },
}))
vi.mock('../middleware/firebaseAuth', () => ({
  db: {},
  firebaseAuth: vi.fn((_req: any, _res: any, next: any) => next()),
}))

const { captured } = vi.hoisted(() => ({ captured: [] as any[] }))

vi.mock('../services/posthog', async () => {
  const actual = await vi.importActual<any>('../services/posthog')
  return {
    ...actual,
    capturePostHog: vi.fn(async (name: string, distinctId: string, props: any) => {
      captured.push({ name, distinctId, props })
      return true
    }),
  }
})

import { capturePostHog } from '../services/posthog'
import { creditsForProduct, proExpiryFromEvent, revenueCatWebhookHandler, computeEntitlement, entitlementHandler, forwardToPostHog, grantReasonFromEvent } from './revenuecat'
import { MemoryFirestore, asFirestore } from '../test/memoryFirestore'
import { charge } from '../services/credits/accounts'

describe('computeEntitlement', () => {
  const now = 1_000_000
  it('isPro true when proExpiresAtMs is in the future', () => {
    expect(computeEntitlement({ entitlement: { proExpiresAtMs: now + 1, source: 'rc_billing' } }, now))
      .toEqual({ isPro: true, source: 'rc_billing', expiresAt: new Date(now + 1).toISOString() })
  })
  it('isPro false when expired or missing', () => {
    expect(computeEntitlement({ entitlement: { proExpiresAtMs: now - 1, source: 'app_store' } }, now).isPro).toBe(false)
    expect(computeEntitlement(undefined, now)).toEqual({ isPro: false, source: null, expiresAt: null })
    expect(computeEntitlement({}, now)).toEqual({ isPro: false, source: null, expiresAt: null })
  })
  it('does not throw on a non-finite proExpiresAtMs (F2)', () => {
    expect(computeEntitlement({ entitlement: { proExpiresAtMs: NaN } }, now))
      .toEqual({ isPro: false, source: null, expiresAt: null })
  })
})

describe('creditsForProduct', () => {
  it('maps every known consumable product id to its credit count', () => {
    expect(creditsForProduct('com.luminalog.credits.5')).toBe(5)
    expect(creditsForProduct('com.luminalog.credits.10')).toBe(10)
    expect(creditsForProduct('com.luminalog.credits.20')).toBe(20)
    expect(creditsForProduct('com.luminalog.credits.50')).toBe(50)
  })

  it('returns null for unknown products (subscriptions, junk)', () => {
    expect(creditsForProduct('com.luminalog.pro.monthly')).toBeNull()
    expect(creditsForProduct('nonsense')).toBeNull()
    expect(creditsForProduct(undefined)).toBeNull()
  })
})

function mockRes() {
  const res: any = { statusCode: 200 }
  res.status = vi.fn((c: number) => { res.statusCode = c; return res })
  res.json = vi.fn((b: any) => { res.body = b; return res })
  return res
}

// Minimal Firestore double: a transaction whose get() reports whether the event
// was already processed, and records set()/update() calls. get() is keyed by
// ref path so the subscription branch's tx.get(eventRef) / tx.get(userRef) can
// be distinguished: `storedEntitlement` seeds what the user doc already has
// (used to test F1's monotonic write).
function mockDb(alreadyProcessed = false, storedEntitlement: { proExpiresAtMs: number } | null = null) {
  const writes: any[] = []
  const tx = {
    get: vi.fn(async (ref: any) => {
      if (ref.path.startsWith('revenuecatEvents/')) return { exists: alreadyProcessed }
      if (ref.path.startsWith('users/')) {
        return storedEntitlement
          ? { exists: true, data: () => ({ entitlement: storedEntitlement }) }
          : { exists: false }
      }
      return { exists: false }
    }),
    set: vi.fn((ref: any, data: any, opts: any) => writes.push({ op: 'set', ref, data, opts })),
    update: vi.fn((ref: any, data: any) => writes.push({ op: 'update', ref, data })),
  }
  const db: any = {
    collection: (name: string) => ({ doc: (id: string) => ({ path: `${name}/${id}` }) }),
    runTransaction: vi.fn(async (fn: any) => fn(tx)),
  }
  return { db, writes, tx }
}

function purchaseEvent(overrides: Record<string, unknown> = {}) {
  return {
    event: {
      type: 'NON_RENEWING_PURCHASE',
      id: 'evt_1',
      app_user_id: 'user-123',
      product_id: 'com.luminalog.credits.10',
      ...overrides,
    },
  }
}

describe('revenueCatWebhookHandler', () => {
  it('rejects a bad secret with 401', async () => {
    const { db } = mockDb()
    const req: any = { headers: { authorization: 'wrong' }, body: purchaseEvent() }
    const res = mockRes()
    await revenueCatWebhookHandler(req, res, db)
    expect(res.statusCode).toBe(401)
  })

  it('accepts the secret from the ?secret= URL query param', async () => {
    const { db, writes } = mockDb(false)
    const req: any = { query: { secret: 'rc_secret_test' }, headers: {}, body: purchaseEvent() }
    const res = mockRes()
    await revenueCatWebhookHandler(req, res, db)
    expect(res.statusCode).toBe(200)
    expect(writes.find(w => w.ref.path === 'users/user-123')).toBeTruthy()
  })

  it('rejects a bad ?secret= query param with 401', async () => {
    const { db } = mockDb()
    const req: any = { query: { secret: 'wrong' }, headers: {}, body: purchaseEvent() }
    const res = mockRes()
    await revenueCatWebhookHandler(req, res, db)
    expect(res.statusCode).toBe(401)
  })

  it('credits the user once for a NON_RENEWING_PURCHASE', async () => {
    const { db, writes } = mockDb(false)
    const req: any = { headers: { authorization: 'rc_secret_test' }, body: purchaseEvent() }
    const res = mockRes()
    await revenueCatWebhookHandler(req, res, db)
    expect(res.statusCode).toBe(200)
    const credited = writes.find(w => w.ref.path === 'users/user-123')
    expect(credited).toBeTruthy()
  })

  it('is idempotent: a re-delivered event credits nothing', async () => {
    const { db, writes } = mockDb(true) // event already recorded
    const req: any = { headers: { authorization: 'rc_secret_test' }, body: purchaseEvent() }
    const res = mockRes()
    await revenueCatWebhookHandler(req, res, db)
    expect(res.statusCode).toBe(200)
    expect(writes.find(w => w.ref.path === 'users/user-123')).toBeUndefined()
  })

  it('ignores non-purchase event types with 200', async () => {
    const { db, writes } = mockDb()
    const req: any = {
      headers: { authorization: 'rc_secret_test' },
      body: purchaseEvent({ type: 'RENEWAL' }),
    }
    const res = mockRes()
    await revenueCatWebhookHandler(req, res, db)
    expect(res.statusCode).toBe(200)
    expect(writes.length).toBe(0)
  })

  it('ignores unknown products with 200 and no write', async () => {
    const { db, writes } = mockDb()
    const req: any = {
      headers: { authorization: 'rc_secret_test' },
      body: purchaseEvent({ product_id: 'com.luminalog.pro.monthly' }),
    }
    const res = mockRes()
    await revenueCatWebhookHandler(req, res, db)
    expect(res.statusCode).toBe(200)
    expect(writes.length).toBe(0)
  })
})

describe('proExpiryFromEvent', () => {
  const base = {
    type: 'INITIAL_PURCHASE',
    entitlement_ids: ['pro'],
    expiration_at_ms: 2_000_000_000_000,
    store: 'RC_BILLING',
  }

  it('returns expiry + source for a pro subscription lifecycle event', () => {
    expect(proExpiryFromEvent(base)).toEqual({ proExpiresAtMs: 2_000_000_000_000, source: 'rc_billing' })
  })

  it('handles RENEWAL, PRODUCT_CHANGE, UNCANCELLATION, CANCELLATION the same way (EXPIRATION tested separately below)', () => {
    for (const type of ['RENEWAL', 'PRODUCT_CHANGE', 'UNCANCELLATION', 'CANCELLATION']) {
      expect(proExpiryFromEvent({ ...base, type })).toEqual({ proExpiresAtMs: 2_000_000_000_000, source: 'rc_billing' })
    }
    // EXPIRATION carries a past expiry; still surfaced (read-time compares to now)
    expect(proExpiryFromEvent({ ...base, type: 'EXPIRATION', expiration_at_ms: 100 }))
      .toEqual({ proExpiresAtMs: 100, source: 'rc_billing' })
  })

  it('maps App Store store to source app_store', () => {
    expect(proExpiryFromEvent({ ...base, store: 'APP_STORE' })?.source).toBe('app_store')
  })

  it('returns null when the pro entitlement is not involved, or no expiry, or a non-subscription type', () => {
    expect(proExpiryFromEvent({ ...base, entitlement_ids: ['other'] })).toBeNull()
    expect(proExpiryFromEvent({ ...base, expiration_at_ms: undefined })).toBeNull()
    expect(proExpiryFromEvent({ ...base, type: 'NON_RENEWING_PURCHASE' })).toBeNull()
    expect(proExpiryFromEvent({ type: 'TEST' })).toBeNull()
  })
})

describe('revenueCatWebhookHandler: subscription entitlement', () => {
  const secret = 'rc_secret_test'
  function subReq() {
    return {
      query: { secret },
      headers: {},
      body: { event: {
        id: 'evt_sub_1', type: 'INITIAL_PURCHASE', app_user_id: 'uid_1',
        entitlement_ids: ['pro'], expiration_at_ms: 2_000_000_000_000, store: 'RC_BILLING',
      } },
    } as any
  }

  it('writes users/{uid}.entitlement for a pro subscription event, once', async () => {
    const { db, writes } = mockDb(false)
    const res = mockRes()
    await revenueCatWebhookHandler(subReq(), res, db)
    expect(res.body).toEqual({ ok: true })
    const entWrite = writes.find((w: any) => w.data?.entitlement)
    expect(entWrite.data.entitlement.proExpiresAtMs).toBe(2_000_000_000_000)
    expect(entWrite.data.entitlement.source).toBe('rc_billing')
  })

  it('is idempotent: a re-delivered event writes nothing', async () => {
    const { db, writes } = mockDb(true) // event already processed
    const res = mockRes()
    await revenueCatWebhookHandler(subReq(), res, db)
    expect(res.body).toEqual({ ok: true })
    expect(writes.find((w: any) => w.data?.entitlement)).toBeUndefined()
  })

  it('ignores non-pro / non-subscription events (still 200)', async () => {
    const { db, writes } = mockDb(false)
    const res = mockRes()
    const req = subReq(); req.body.event.entitlement_ids = ['other']
    await revenueCatWebhookHandler(req, res, db)
    expect(res.body).toEqual({ ok: true })
    expect(writes.find((w: any) => w.data?.entitlement)).toBeUndefined()
  })
})

describe('revenueCatWebhookHandler: monotonic entitlement write (F1)', () => {
  const secret = 'rc_secret_test'
  function subReq(expirationAtMs: number, id = 'evt_sub_2') {
    return {
      query: { secret },
      headers: {},
      body: { event: {
        id, type: 'RENEWAL', app_user_id: 'uid_1',
        entitlement_ids: ['pro'], expiration_at_ms: expirationAtMs, store: 'RC_BILLING',
      } },
    } as any
  }

  it('does not downgrade entitlement when the incoming event has a smaller proExpiresAtMs than stored', async () => {
    const { db, writes } = mockDb(false, { proExpiresAtMs: 5_000_000_000_000 })
    const res = mockRes()
    await revenueCatWebhookHandler(subReq(1_000_000_000_000), res, db)
    expect(res.body).toEqual({ ok: true })
    expect(writes.find((w: any) => w.ref.path.startsWith('users/') && w.data?.entitlement)).toBeUndefined()
    const eventWrite = writes.find((w: any) => w.ref.path === 'revenuecatEvents/evt_sub_2')
    expect(eventWrite).toBeTruthy()
    expect(eventWrite.data.applied).toBe(false)
    expect(eventWrite.data.proExpiresAtMs).toBe(1_000_000_000_000) // event marker still records what arrived
  })

  it('updates entitlement when the incoming event has a larger or equal proExpiresAtMs than stored', async () => {
    const { db, writes } = mockDb(false, { proExpiresAtMs: 1_000_000_000_000 })
    const res = mockRes()
    await revenueCatWebhookHandler(subReq(5_000_000_000_000), res, db)
    expect(res.body).toEqual({ ok: true })
    const entWrite = writes.find((w: any) => w.data?.entitlement)
    expect(entWrite).toBeTruthy()
    expect(entWrite.data.entitlement.proExpiresAtMs).toBe(5_000_000_000_000)
    const eventWrite = writes.find((w: any) => w.ref.path === 'revenuecatEvents/evt_sub_2')
    expect(eventWrite.data.applied).toBe(true)
  })

  it('updates entitlement when the incoming event equals the stored expiry', async () => {
    const { db, writes } = mockDb(false, { proExpiresAtMs: 3_000_000_000_000 })
    const res = mockRes()
    await revenueCatWebhookHandler(subReq(3_000_000_000_000), res, db)
    const entWrite = writes.find((w: any) => w.data?.entitlement)
    expect(entWrite).toBeTruthy()
    expect(entWrite.data.entitlement.proExpiresAtMs).toBe(3_000_000_000_000)
  })

  it('updates entitlement when there is no stored entitlement yet (first pro event)', async () => {
    const { db, writes } = mockDb(false, null)
    const res = mockRes()
    await revenueCatWebhookHandler(subReq(2_000_000_000_000), res, db)
    const entWrite = writes.find((w: any) => w.data?.entitlement)
    expect(entWrite).toBeTruthy()
    expect(entWrite.data.entitlement.proExpiresAtMs).toBe(2_000_000_000_000)
  })
})

// Minimal Firestore double for entitlementHandler: users/{uid}.get() resolves to
// the given snapshot ({ exists, data }).
function mockUserDb(snap: { exists: boolean; data?: () => any }) {
  return { collection: () => ({ doc: () => ({ get: async () => snap }) }) } as any
}

describe('entitlementHandler', () => {
  it('returns isPro true with source/expiresAt when the user doc has a future proExpiresAtMs', async () => {
    const snap = {
      exists: true,
      data: () => ({ entitlement: { proExpiresAtMs: 4_000_000_000_000, source: 'app_store' } }),
    }
    const req: any = { uid: 'user-123' }
    const res = mockRes()
    await entitlementHandler(req, res, mockUserDb(snap))
    expect(res.body).toEqual({
      isPro: true,
      source: 'app_store',
      expiresAt: new Date(4_000_000_000_000).toISOString(),
    })
  })

  it('returns isPro false / null fields when the user doc does not exist', async () => {
    const req: any = { uid: 'user-123' }
    const res = mockRes()
    await entitlementHandler(req, res, mockUserDb({ exists: false }))
    expect(res.body).toEqual({ isPro: false, source: null, expiresAt: null })
  })

  it('returns 401 unauthenticated when there is no uid on the request', async () => {
    const req: any = {}
    const res = mockRes()
    await entitlementHandler(req, res, mockUserDb({ exists: false }))
    expect(res.statusCode).toBe(401)
    expect(res.body).toEqual({ error: 'unauthenticated' })
  })
})

describe('forwardToPostHog', () => {
  beforeEach(() => { captured.length = 0 })

  it('maps each subscription lifecycle type to its analytics event', async () => {
    const cases: [string, string][] = [
      ['INITIAL_PURCHASE', 'subscription_started'],
      ['TRIAL_STARTED', 'trial_started'],
      ['TRIAL_CONVERTED', 'trial_converted'],
      ['RENEWAL', 'subscription_renewed'],
      ['CANCELLATION', 'subscription_cancelled'],
      ['EXPIRATION', 'subscription_expired'],
    ]
    for (const [type, expected] of cases) {
      captured.length = 0
      await forwardToPostHog({ type, app_user_id: 'uid1', store: 'APP_STORE' })
      expect(captured.map((c) => c.name)).toEqual([expected])
    }
  })

  it('keys the event on app_user_id, which is the Firebase uid on both rails', async () => {
    await forwardToPostHog({ type: 'RENEWAL', app_user_id: 'uid42', store: 'RC_BILLING' })
    expect(captured[0].distinctId).toBe('uid42')
    expect(captured[0].props.store).toBe('rc_billing')
  })

  it('carries revenue and product, and never anything resembling content', async () => {
    await forwardToPostHog({
      type: 'INITIAL_PURCHASE',
      app_user_id: 'uid1',
      store: 'APP_STORE',
      product_id: 'com.luminalog.pro.monthly',
      price: 19.99,
      currency: 'USD',
      period_type: 'NORMAL',
    })
    expect(captured[0].props).toEqual({
      store: 'app_store',
      product_id: 'com.luminalog.pro.monthly',
      period_type: 'NORMAL',
      price: 19.99,
      currency: 'USD',
    })
  })

  it('ignores event types outside the list, so the project does not fill with noise', async () => {
    await forwardToPostHog({ type: 'NON_RENEWING_PURCHASE', app_user_id: 'uid1' })
    await forwardToPostHog({ type: 'TEST', app_user_id: 'uid1' })
    expect(captured).toHaveLength(0)
  })

  it('ignores an event with no app_user_id rather than inventing a distinct id', async () => {
    await forwardToPostHog({ type: 'RENEWAL' })
    expect(captured).toHaveLength(0)
  })
})

describe('revenueCatWebhookHandler analytics safety', () => {
  it('still returns 200 when the PostHog capture throws', async () => {
    ;(capturePostHog as any).mockImplementationOnce(async () => { throw new Error('ph down') })
    const res = mockRes()
    const { db } = mockDb()
    await revenueCatWebhookHandler(
      { query: { secret: 'rc_secret_test' }, headers: {}, body: { event: { type: 'RENEWAL', app_user_id: 'uid1', id: 'evt1', entitlement_ids: ['pro'], expiration_at_ms: Date.now() + 1000, store: 'APP_STORE' } } } as any,
      res,
      db as any,
    )
    // A non-2xx makes RevenueCat retry, and a retried entitlement event is a
    // production incident caused by an analytics vendor. Never let that happen.
    expect(res.statusCode).toBe(200)
    expect(res.body).toEqual({ ok: true })
  })
})

describe('revenueCatWebhookHandler: tier and monthly allowance', () => {
  const secret = 'rc_secret_test'
  const DAY = 24 * 60 * 60 * 1000
  const P = Date.now() - 60_000 // purchased a minute ago
  const EXPIRY = P + 30 * DAY

  function subEvent(overrides: Record<string, unknown> = {}) {
    return {
      query: { secret }, headers: {},
      body: { event: {
        id: 'evt_a', type: 'INITIAL_PURCHASE', app_user_id: 'uid_1', entitlement_ids: ['pro'],
        expiration_at_ms: EXPIRY, purchased_at_ms: P, store: 'APP_STORE', ...overrides,
      } },
    } as any
  }
  async function deliver(memory: MemoryFirestore, overrides: Record<string, unknown> = {}) {
    const res = mockRes()
    await revenueCatWebhookHandler(subEvent(overrides), res, asFirestore(memory))
    return res
  }

  it('maps event types to allowance changes', () => {
    expect(grantReasonFromEvent({ type: 'INITIAL_PURCHASE' })).toBe('purchase')
    expect(grantReasonFromEvent({ type: 'RENEWAL' })).toBe('renewal')
    expect(grantReasonFromEvent({ type: 'PRODUCT_CHANGE' })).toBe('product_change')
    expect(grantReasonFromEvent({ type: 'CANCELLATION', cancel_reason: 'CUSTOMER_SUPPORT' })).toBe('refund')
    // An ordinary cancellation keeps the allowance until the period ends.
    expect(grantReasonFromEvent({ type: 'CANCELLATION', cancel_reason: 'UNSUBSCRIBE' })).toBeNull()
    expect(grantReasonFromEvent({ type: 'EXPIRATION' })).toBeNull()
    expect(grantReasonFromEvent({ type: 'UNCANCELLATION' })).toBeNull()
  })

  it('writes entitlement.tier pro with the existing entitlement fields', async () => {
    const memory = new MemoryFirestore()
    expect((await deliver(memory)).body).toEqual({ ok: true })
    expect(memory.data('users/uid_1')?.entitlement).toMatchObject({ proExpiresAtMs: EXPIRY, source: 'app_store', tier: 'pro' })
  })

  it('writes entitlement.tier pro_plus when the event carries the pro_plus entitlement', async () => {
    const memory = new MemoryFirestore()
    await deliver(memory, { entitlement_ids: ['pro', 'pro_plus'], product_id: 'com.luminalog.proplus.monthly' })
    expect(memory.data('users/uid_1')?.entitlement.tier).toBe('pro_plus')
    expect(memory.data('creditAccounts/uid_1')).toMatchObject({ tier: 'pro_plus', allowanceMicroUsd: 60_000_000 })
  })

  it('grants the monthly allowance on INITIAL_PURCHASE, starting at the purchase time', async () => {
    const memory = new MemoryFirestore()
    await deliver(memory)
    expect(memory.data('creditAccounts/uid_1')).toMatchObject({
      tier: 'pro', periodStartMs: P, allowanceMicroUsd: 20_000_000, usedMicroUsd: 0,
    })
    expect(memory.data(`creditGrants/uid_1_${P}`)).toMatchObject({
      uid: 'uid_1', tier: 'pro', allowanceMicroUsd: 20_000_000, reason: 'purchase', eventId: 'evt_a',
    })
  })

  it('a replayed event changes nothing', async () => {
    const memory = new MemoryFirestore()
    await deliver(memory)
    await charge({ uid: 'uid_1', microUsd: 123_000, origin: 'user', nowMs: Date.now() }, asFirestore(memory))
    const writes = memory.writes
    const res = await deliver(memory)
    expect(res.body).toEqual({ ok: true })
    expect(memory.writes).toBe(writes)
    expect(memory.data('creditAccounts/uid_1')).toMatchObject({ periodStartMs: P, usedMicroUsd: 123_000 })
    expect(memory.ids('creditGrants')).toHaveLength(1)
  })

  it('a PRODUCT_CHANGE to Pro Plus keeps what was used and raises the allowance', async () => {
    const memory = new MemoryFirestore()
    await deliver(memory)
    await charge({ uid: 'uid_1', microUsd: 9_000_000, origin: 'user', nowMs: Date.now() }, asFirestore(memory))
    await deliver(memory, { id: 'evt_up', type: 'PRODUCT_CHANGE', entitlement_ids: ['pro', 'pro_plus'] })
    expect(memory.data('users/uid_1')?.entitlement.tier).toBe('pro_plus')
    expect(memory.data('creditAccounts/uid_1')).toMatchObject({
      tier: 'pro_plus', periodStartMs: P, allowanceMicroUsd: 60_000_000, usedMicroUsd: 9_000_000,
    })
  })

  it('a refund leaves nothing remaining', async () => {
    const memory = new MemoryFirestore()
    await deliver(memory)
    await charge({ uid: 'uid_1', microUsd: 2_500_000, origin: 'user', nowMs: Date.now() }, asFirestore(memory))
    await deliver(memory, { id: 'evt_refund', type: 'CANCELLATION', cancel_reason: 'CUSTOMER_SUPPORT' })
    expect(memory.data('creditAccounts/uid_1')).toMatchObject({ allowanceMicroUsd: 2_500_000, usedMicroUsd: 2_500_000 })
  })

  it('an ordinary cancellation or expiry does not touch the account', async () => {
    const memory = new MemoryFirestore()
    await deliver(memory)
    const before = { ...memory.data('creditAccounts/uid_1') }
    await deliver(memory, { id: 'evt_cancel', type: 'CANCELLATION', cancel_reason: 'UNSUBSCRIBE' })
    await deliver(memory, { id: 'evt_exp', type: 'EXPIRATION' })
    expect(memory.data('creditAccounts/uid_1')).toEqual(before)
  })

  it('still stores the entitlement and returns 200 when the allowance write fails', async () => {
    const memory = new MemoryFirestore()
    memory.failWhen = (_op, path) => path.startsWith('creditAccounts/')
    const err = vi.spyOn(console, 'error').mockImplementation(() => {})
    const res = await deliver(memory)
    err.mockRestore()
    expect(res.statusCode).toBe(200)
    expect(res.body).toEqual({ ok: true })
    expect(memory.data('users/uid_1')?.entitlement).toMatchObject({ proExpiresAtMs: EXPIRY, tier: 'pro' })
  })
})
