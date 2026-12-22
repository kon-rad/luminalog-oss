import { vi, describe, it, expect, beforeEach } from 'vitest'

vi.mock('../config', () => ({ config: {}, enforceProEnabled: () => false }))
vi.mock('../middleware/firebaseAuth', () => ({
  db: {},
  firebaseAuth: function firebaseAuth(_req: any, _res: any, next: any) { next() },
}))

import { creditsHandler, creditsUsageHandler, creditsRouter } from './credits'
import { MemoryFirestore, asFirestore } from '../test/memoryFirestore'
import { charge, ensureCurrentPeriod, addMonthMs } from '../services/credits/accounts'
import { recordUsage } from '../services/credits/metering'

const DAY = 24 * 60 * 60 * 1000
const NOW = Date.now()
const noLookup = async () => null

let memory: MemoryFirestore
let fs: FirebaseFirestore.Firestore
beforeEach(() => { memory = new MemoryFirestore(); fs = asFirestore(memory) })

function mockRes() {
  const res: any = { statusCode: 200, headers: {} as Record<string, string> }
  res.status = (c: number) => { res.statusCode = c; return res }
  res.json = (b: any) => { res.body = b; return res }
  res.setHeader = (k: string, v: string) => { res.headers[k] = v }
  return res
}
const deps = () => ({ database: fs, lookup: noLookup, now: () => NOW })
function subscribe(tier: 'pro' | 'pro_plus' = 'pro', uid = 'u') {
  memory.docs.set(`users/${uid}`, { entitlement: { proExpiresAtMs: NOW + 30 * DAY, source: 'app_store', tier } })
}
async function usage(uid: string, atMs: number, over: Record<string, any> = {}) {
  await recordUsage({
    context: { uid, route: '/v1/ai/chat/', origin: 'user', feature: 'chat', payer: 'argo', tier: 'pro', charge: true, ...over.context },
    atMs, provider: 'venice', model: 'deepseek-v4-1-flash-uncensored', inputTokens: 1, outputTokens: 1,
    reportedCostUsd: over.cost ?? 0.0035, characters: null, audioSeconds: null, failed: false,
  }, fs)
}

describe('GET /v1/credits', () => {
  it('is authenticated', () => {
    for (const layer of (creditsRouter as any).stack) {
      expect(layer.route.stack[0].name).toBe('firebaseAuth')
    }
    expect((creditsRouter as any).stack.map((l: any) => l.route.path)).toEqual(['/', '/usage'])
  })

  it('401s without a uid', async () => {
    const res = mockRes()
    await creditsHandler({} as any, res, deps())
    expect(res.statusCode).toBe(401)
  })

  it('returns zeros and null period fields for a free account, with no mode field', async () => {
    const res = mockRes()
    await creditsHandler({ uid: 'u' } as any, res, deps())
    expect(res.body).toEqual({
      tier: 'free', allowanceCredits: 0, usedCredits: 0, remainingCredits: 0,
      userUsedCredits: 0, backgroundUsedCredits: 0, backgroundReserveCredits: 0,
      periodStartMs: null, resetsAtMs: null, catalogVersion: '2026-12-22.1',
      catalog: { pro: { allowanceCredits: 2000 }, pro_plus: { allowanceCredits: 6000 } },
    })
    expect(res.body).not.toHaveProperty('mode')
    expect(memory.ids('creditAccounts')).toEqual([])
  })

  it('returns the contract shape for a Pro subscriber, in credits rounded to two decimals', async () => {
    subscribe('pro')
    await ensureCurrentPeriod('u', 'pro', NOW, fs)
    await charge({ uid: 'u', microUsd: 3_002_500, origin: 'user', nowMs: NOW }, fs)
    await charge({ uid: 'u', microUsd: 1_122_500, origin: 'background', nowMs: NOW }, fs)
    const res = mockRes()
    await creditsHandler({ uid: 'u' } as any, res, deps())
    expect(res.body).toEqual({
      tier: 'pro', allowanceCredits: 2000, usedCredits: 412.5, remainingCredits: 1587.5,
      userUsedCredits: 300.25, backgroundUsedCredits: 112.25, backgroundReserveCredits: 300,
      periodStartMs: NOW, resetsAtMs: addMonthMs(NOW), catalogVersion: '2026-12-22.1',
      catalog: { pro: { allowanceCredits: 2000 }, pro_plus: { allowanceCredits: 6000 } },
    })
    expect(res.headers['Cache-Control']).toBe('no-store')
  })

  it('creates the first period for an existing subscriber who has made no AI call yet', async () => {
    subscribe('pro_plus')
    const res = mockRes()
    await creditsHandler({ uid: 'u' } as any, res, deps())
    expect(res.body).toMatchObject({ tier: 'pro_plus', allowanceCredits: 6000, usedCredits: 0, remainingCredits: 6000, backgroundReserveCredits: 900 })
  })

  it('never reports a negative remaining balance', async () => {
    subscribe('pro')
    await ensureCurrentPeriod('u', 'pro', NOW, fs)
    await charge({ uid: 'u', microUsd: 20_000_900, origin: 'user', nowMs: NOW }, fs)
    const res = mockRes()
    await creditsHandler({ uid: 'u' } as any, res, deps())
    expect(res.body).toMatchObject({ remainingCredits: 0, usedCredits: 2000.09 })
  })

  it('500s when Firestore is unavailable, so the client hides the meter', async () => {
    memory.failWhen = () => true
    const err = vi.spyOn(console, 'error').mockImplementation(() => {})
    const res = mockRes()
    await creditsHandler({ uid: 'u' } as any, res, deps())
    err.mockRestore()
    expect(res.statusCode).toBe(500)
  })
})

describe('GET /v1/credits/usage', () => {
  it('lists the caller\'s events newest first, with only the contract fields', async () => {
    await usage('u', NOW - 3000)
    await usage('u', NOW - 1000, { context: { origin: 'background', feature: 'summary' } })
    await usage('u', NOW - 2000)
    const res = mockRes()
    await creditsUsageHandler({ uid: 'u', query: {} } as any, res, deps())
    expect(res.body.items.map((i: any) => i.atMs)).toEqual([NOW - 1000, NOW - 2000, NOW - 3000])
    expect(res.body.items[0]).toEqual({
      id: expect.any(String), atMs: NOW - 1000, feature: 'summary', origin: 'background',
      credits: 1.23, model: 'deepseek-v4-1-flash-uncensored', unit: 'tokens',
    })
    expect(res.body.nextBefore).toBeNull()
  })

  it('never returns another user\'s events, including a uid that shares a prefix', async () => {
    await usage('u', NOW - 1000)
    await usage('u2', NOW - 900)
    await usage('u_1', NOW - 800)
    await usage('other', NOW - 700)
    const res = mockRes()
    await creditsUsageHandler({ uid: 'u', query: {} } as any, res, deps())
    expect(res.body.items).toHaveLength(1)
    expect(res.body.items[0].atMs).toBe(NOW - 1000)
  })

  it('pages with limit and before', async () => {
    for (let i = 1; i <= 5; i++) await usage('u', NOW - i * 1000)
    const first = mockRes()
    await creditsUsageHandler({ uid: 'u', query: { limit: '2' } } as any, first, deps())
    expect(first.body.items.map((i: any) => i.atMs)).toEqual([NOW - 1000, NOW - 2000])
    expect(first.body.nextBefore).toBe(NOW - 2000)
    const second = mockRes()
    await creditsUsageHandler({ uid: 'u', query: { limit: '2', before: String(first.body.nextBefore) } } as any, second, deps())
    expect(second.body.items.map((i: any) => i.atMs)).toEqual([NOW - 3000, NOW - 4000])
    const last = mockRes()
    await creditsUsageHandler({ uid: 'u', query: { limit: '2', before: String(second.body.nextBefore) } } as any, last, deps())
    expect(last.body.items.map((i: any) => i.atMs)).toEqual([NOW - 5000])
    expect(last.body.nextBefore).toBeNull()
  })

  it('ignores a malformed limit or cursor', async () => {
    await usage('u', NOW - 1000)
    const res = mockRes()
    await creditsUsageHandler({ uid: 'u', query: { limit: 'all', before: '-1' } } as any, res, deps())
    expect(res.body.items).toHaveLength(1)
  })

  it('shows an own-key call with zero credits', async () => {
    await usage('u', NOW - 1000, { context: { payer: 'user_key', charge: false } })
    const res = mockRes()
    await creditsUsageHandler({ uid: 'u', query: {} } as any, res, deps())
    expect(res.body.items[0].credits).toBe(0)
  })

  it('401s without a uid and 500s when the query fails', async () => {
    const anon = mockRes()
    await creditsUsageHandler({ query: {} } as any, anon, deps())
    expect(anon.statusCode).toBe(401)
    memory.failWhen = () => true
    const err = vi.spyOn(console, 'error').mockImplementation(() => {})
    const res = mockRes()
    await creditsUsageHandler({ uid: 'u', query: {} } as any, res, deps())
    err.mockRestore()
    expect(res.statusCode).toBe(500)
  })
})
