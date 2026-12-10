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
import { creditsForProduct, proExpiryFromEvent, revenueCatWebhookHandler, computeEntitlement, entitlementHandler, forwardToPostHog } from './revenuecat'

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
function mockDb(alreadyProcessed = false, storedEntitlement: { proExpiresAtMs: number } | null = null, deletionMarker = false) {
  const writes: any[] = []
  const tx = {
    get: vi.fn(async (ref: any) => {
      if (ref.path.startsWith('accountDeletionMarkers/')) return { exists: deletionMarker }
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


describe('revenueCatWebhookHandler: deleted accounts', () => {
  it.each([
    purchaseEvent(),
    { event: { id: 'sub', type: 'RENEWAL', app_user_id: 'user-123', entitlement_ids: ['pro'], expiration_at_ms: 2_000_000_000_000 } },
  ])('acknowledges a delayed event without recreating the account', async (body) => {
    const { db, writes } = mockDb(false, null, true)
    const res = mockRes()
    await revenueCatWebhookHandler({ headers: { authorization: 'rc_secret_test' }, body } as any, res, db)
    expect(res.statusCode).toBe(200)
    expect(writes).toEqual([])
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
