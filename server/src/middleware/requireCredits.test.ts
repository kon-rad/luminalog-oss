import { vi, describe, it, expect, beforeEach } from 'vitest'

const { state } = vi.hoisted(() => ({ state: { config: {} as Record<string, any> } }))

vi.mock('./firebaseAuth', () => ({
  firebaseAuth: (req: any, _res: any, next: any) => { req.uid = 'u'; next() },
  db: {},
}))
vi.mock('../config', () => ({
  get config() { return state.config },
  enforceProEnabled: () => false,
  enforceAiConsentEnabled: () => false,
}))

import { runCreditsGate, creditsGate, clientUnderstandsCredits, type CreditsGateOptions } from './requireCredits'
import { MemoryFirestore, asFirestore } from '../test/memoryFirestore'
import { aiSelection } from '../services/aiSelection'
import { usageContext, type UsageContext } from '../services/usageLog'
import { recordUsage } from '../services/credits/metering'
import { addMonthMs, charge, ensureCurrentPeriod } from '../services/credits/accounts'

const DAY = 24 * 60 * 60 * 1000
const NOW = Date.now()
const FUTURE = NOW + 30 * DAY
const PRO = 6_000_000
const CHAT: CreditsGateOptions = { feature: 'chat' }
const NEW_CLIENT = { 'x-argo-capabilities': 'credits' }

let memory: MemoryFirestore
let fs: FirebaseFirestore.Firestore

function mockRes() {
  const res: any = { statusCode: 200, headersSent: false }
  res.status = (c: number) => { res.statusCode = c; return res }
  res.json = (b: any) => { res.body = b; res.headersSent = true; return res }
  return res
}
function request(headers: Record<string, string> = {}, uid: string | undefined = 'u') {
  return { uid, headers, baseUrl: '/v1/ai/chat', path: '/' } as any
}
const noLookup = vi.fn(async () => null)

/** Run the gate the way a request does: inside the usage context firebaseAuth opens. */
async function gate(
  headers: Record<string, string> = {}, options: CreditsGateOptions = CHAT,
  extra: { lookup?: any; now?: number; key?: string; uid?: string } = {},
) {
  const context: UsageContext = { uid: extra.uid ?? 'u', route: '/v1/ai/chat/', origin: headers['x-argo-ai-origin'] === 'background' ? 'background' : 'user' }
  const res = mockRes()
  const next = vi.fn()
  const run = () => usageContext.run(context, () =>
    runCreditsGate(request(headers, extra.uid ?? 'u'), res, next, options, {
      database: fs, lookup: extra.lookup ?? noLookup, now: () => extra.now ?? NOW,
    }))
  await (extra.key ? aiSelection.run({ key: extra.key }, run) : run())
  return { res, next, context }
}

function subscribe(tier?: 'pro' | 'pro_plus', uid = 'u') {
  memory.docs.set(`users/${uid}`, { entitlement: { proExpiresAtMs: FUTURE, source: 'app_store', ...(tier ? { tier } : {}) } })
}
/** A subscriber whose period has `remaining` microUsd left. */
async function subscriberWith(remaining: number, tier: 'pro' | 'pro_plus' = 'pro') {
  subscribe(tier)
  const account = await ensureCurrentPeriod('u', tier, NOW, fs)
  const used = account.allowanceMicroUsd - remaining
  if (used > 0) await charge({ uid: 'u', microUsd: used, origin: 'user', nowMs: NOW }, fs)
  return account
}

beforeEach(() => {
  memory = new MemoryFirestore()
  fs = asFirestore(memory)
  state.config = {}
  noLookup.mockClear()
})

describe('capability header', () => {
  it('recognises credits alone or in a list, in any case', () => {
    expect(clientUnderstandsCredits(request({ 'x-argo-capabilities': 'credits' }))).toBe(true)
    expect(clientUnderstandsCredits(request({ 'x-argo-capabilities': 'Foo, Credits' }))).toBe(true)
    expect(clientUnderstandsCredits(request({ 'x-argo-capabilities': 'creditsx' }))).toBe(false)
    expect(clientUnderstandsCredits(request({}))).toBe(false)
  })
})

describe('requireCredits: no subscription', () => {
  it('401s when no upstream auth middleware set req.uid', async () => {
    const res = mockRes()
    const next = vi.fn()
    await runCreditsGate({ headers: {} } as any, res, next, CHAT, { database: fs, lookup: noLookup })
    expect(res.statusCode).toBe(401)
    expect(next).not.toHaveBeenCalled()
  })

  it('refuses a non-subscriber on a new build with the full pro_required body', async () => {
    const { res, next } = await gate(NEW_CLIENT)
    expect(next).not.toHaveBeenCalled()
    expect(res.statusCode).toBe(402)
    expect(res.body).toEqual({ error: 'pro_required', tier: 'free', remainingCredits: 0, resetsAtMs: null, upgradeTier: null })
  })

  it('refuses a non-subscriber on an older build with the body it already handles', async () => {
    const { res, next } = await gate({})
    expect(next).not.toHaveBeenCalled()
    expect(res.statusCode).toBe(402)
    expect(res.body).toEqual({ error: 'pro_required' })
  })

  it('refuses an expired subscription and creates no account for it', async () => {
    memory.docs.set('users/u', { entitlement: { proExpiresAtMs: NOW - DAY, source: 'app_store', tier: 'pro' } })
    const { res } = await gate(NEW_CLIENT)
    expect(res.statusCode).toBe(402)
    expect(res.body.error).toBe('pro_required')
    expect(memory.ids('creditAccounts')).toEqual([])
  })

  it('does not depend on ENFORCE_PRO: the flag is off here and the gate still refuses', async () => {
    // The config mock reports enforceProEnabled() === false throughout this file.
    expect((await gate(NEW_CLIENT)).res.statusCode).toBe(402)
  })

  it('self-heals a missed webhook from RevenueCat, then admits the call', async () => {
    const lookup = vi.fn(async () => ({ proExpiresAtMs: FUTURE, source: 'rc_billing', tier: 'pro_plus' as const }))
    const { res, next, context } = await gate(NEW_CLIENT, CHAT, { lookup })
    expect(lookup).toHaveBeenCalledWith('u')
    expect(next).toHaveBeenCalledOnce()
    expect(res.body).toBeUndefined()
    expect(memory.data('users/u')?.entitlement).toMatchObject({ proExpiresAtMs: FUTURE, source: 'rc_billing', tier: 'pro_plus' })
    expect(context.tier).toBe('pro_plus')
    expect(memory.data('creditAccounts/u')).toMatchObject({ tier: 'pro_plus', allowanceMicroUsd: 22_000_000 })
  })

  it('500s when the entitlement cannot be read, as requirePro did', async () => {
    memory.failWhen = (op, path) => op === 'get' && path === 'users/u'
    const { res, next } = await gate(NEW_CLIENT)
    expect(next).not.toHaveBeenCalled()
    expect(res.statusCode).toBe(500)
  })
})

describe('requireCredits: subscribers', () => {
  it('gives an existing subscriber a first period on their first request, with no webhook', async () => {
    subscribe() // an entitlement stored before tiers existed: no `tier` field
    const { next, context } = await gate(NEW_CLIENT)
    expect(next).toHaveBeenCalledOnce()
    expect(memory.data('creditAccounts/u')).toMatchObject({
      tier: 'pro', periodStartMs: NOW, periodEndMs: addMonthMs(NOW), allowanceMicroUsd: PRO, usedMicroUsd: 0,
    })
    expect(context).toMatchObject({ feature: 'chat', payer: 'argo', tier: 'pro', charge: true })
    expect(context.legacy).toBeUndefined()
  })

  it('admits a subscriber with allowance left, on new and old builds alike', async () => {
    await subscriberWith(5_000_000)
    expect((await gate(NEW_CLIENT)).next).toHaveBeenCalledOnce()
    expect((await gate({})).next).toHaveBeenCalledOnce()
  })

  it('refuses a new build with allowance_exhausted when nothing is left', async () => {
    const account = await subscriberWith(0)
    const { res, next } = await gate(NEW_CLIENT)
    expect(next).not.toHaveBeenCalled()
    expect(res.statusCode).toBe(402)
    expect(res.body).toEqual({
      error: 'allowance_exhausted', tier: 'pro', remainingCredits: 0,
      resetsAtMs: account.periodEndMs, upgradeTier: 'pro_plus',
    })
  })

  it('reports zero remaining, not a negative number, after an overshoot', async () => {
    await subscriberWith(-40_000)
    expect((await gate(NEW_CLIENT)).res.body).toMatchObject({ error: 'allowance_exhausted', remainingCredits: 0 })
  })

  it('offers no upgrade to a Pro Plus subscriber', async () => {
    await subscriberWith(0, 'pro_plus')
    expect((await gate(NEW_CLIENT)).res.body).toMatchObject({ error: 'allowance_exhausted', tier: 'pro_plus', upgradeTier: null })
  })

  it('admits again once the period has rolled over', async () => {
    const account = await subscriberWith(0)
    memory.docs.set('users/u', { entitlement: { proExpiresAtMs: account.periodEndMs + 40 * DAY, source: 'app_store', tier: 'pro' } })
    const { next } = await gate(NEW_CLIENT, CHAT, { now: account.periodEndMs + 1000 })
    expect(next).toHaveBeenCalledOnce()
    expect(memory.data('creditAccounts/u')).toMatchObject({ periodStartMs: account.periodEndMs, usedMicroUsd: 0 })
  })

  it('refuses a background call inside the reserve with allowance_reserved', async () => {
    // Pro keeps 300 credits (3,000,000 microUsd) for calls the user starts.
    const account = await subscriberWith(900_000)
    const { res, next } = await gate({ ...NEW_CLIENT, 'x-argo-ai-origin': 'background' })
    expect(next).not.toHaveBeenCalled()
    expect(res.statusCode).toBe(402)
    expect(res.body).toEqual({
      error: 'allowance_reserved', tier: 'pro', remainingCredits: 90,
      resetsAtMs: account.periodEndMs, upgradeTier: 'pro_plus',
    })
  })

  it('lets the user\'s own call through at the same balance, and background calls above the reserve', async () => {
    await subscriberWith(900_000)
    expect((await gate(NEW_CLIENT)).next).toHaveBeenCalledOnce()
    memory.docs.delete('creditAccounts/u')
    await subscriberWith(900_001)
    expect((await gate({ ...NEW_CLIENT, 'x-argo-ai-origin': 'background' })).next).toHaveBeenCalledOnce()
  })

  it('subscription-only routes pass at zero balance but still need a subscription', async () => {
    const poll: CreditsGateOptions = { feature: 'entry_map', check: 'subscription' }
    await subscriberWith(0)
    expect((await gate(NEW_CLIENT, poll)).next).toHaveBeenCalledOnce()
    memory.docs.delete('users/u')
    expect((await gate(NEW_CLIENT, poll)).res.body.error).toBe('pro_required')
  })

  it('allows the call and logs when the account cannot be read', async () => {
    subscribe('pro')
    memory.failWhen = (_op, path) => path.startsWith('creditAccounts/')
    const { res, next, context } = await gate(NEW_CLIENT)
    expect(next).toHaveBeenCalledOnce()
    expect(res.body).toBeUndefined()
    // Still marked to charge, so the usage is not lost if the account recovers.
    expect(context).toMatchObject({ payer: 'argo', charge: true })
  })
})

describe('requireCredits: older builds (no capability header)', () => {
  it('keeps working at zero under the daily cap, and marks the call as legacy', async () => {
    await subscriberWith(0)
    const { res, next, context } = await gate({})
    expect(next).toHaveBeenCalledOnce()
    expect(res.body).toBeUndefined()
    expect(context.legacy).toBe(true)
  })

  it('gets pro_required, and only pro_required, once the daily cap is passed', async () => {
    await subscriberWith(0)
    // Default cap: 200 credits, which is 2,000,000 microUsd.
    await charge({ uid: 'u', microUsd: 1_999_999, origin: 'user', legacy: true, nowMs: NOW }, fs)
    expect((await gate({})).next).toHaveBeenCalledOnce()
    await charge({ uid: 'u', microUsd: 1, origin: 'user', legacy: true, nowMs: NOW }, fs)
    const { res, next } = await gate({})
    expect(next).not.toHaveBeenCalled()
    expect(res.statusCode).toBe(402)
    expect(res.body).toEqual({ error: 'pro_required' })
  })

  it('gets a fresh cap the next UTC day', async () => {
    await subscriberWith(0)
    await charge({ uid: 'u', microUsd: 2_000_000, origin: 'user', legacy: true, nowMs: NOW }, fs)
    expect((await gate({})).res.statusCode).toBe(402)
    expect((await gate({}, CHAT, { now: NOW + DAY })).next).toHaveBeenCalledOnce()
  })

  it('reads the cap from CREDITS_LEGACY_DAILY_CAP_CREDITS', async () => {
    await subscriberWith(0)
    state.config = { CREDITS_LEGACY_DAILY_CAP_CREDITS: 0 }
    expect((await gate({})).res.body).toEqual({ error: 'pro_required' })
    state.config = { CREDITS_LEGACY_DAILY_CAP_CREDITS: 50 }
    await charge({ uid: 'u', microUsd: 499_999, origin: 'user', legacy: true, nowMs: NOW }, fs)
    expect((await gate({})).next).toHaveBeenCalledOnce()
    await charge({ uid: 'u', microUsd: 1, origin: 'user', legacy: true, nowMs: NOW }, fs)
    expect((await gate({})).res.statusCode).toBe(402)
  })

  it('never receives allowance_exhausted or allowance_reserved, whatever the balance or origin', async () => {
    const seen: any[] = []
    for (const remaining of [900_000, 1, 0, -5]) {
      memory.docs.delete('creditAccounts/u')
      await subscriberWith(remaining)
      const variants: Array<Record<string, string>> = [{}, { 'x-argo-ai-origin': 'background' }, { 'x-argo-capabilities': 'something-else' }]
      for (const headers of variants) {
        seen.push((await gate(headers)).res.body)
        await charge({ uid: 'u', microUsd: 2_000_000, origin: 'user', legacy: true, nowMs: NOW }, fs)
        seen.push((await gate(headers)).res.body)
        memory.docs.delete('creditAccounts/u')
        await subscriberWith(remaining)
      }
    }
    const bodies = seen.filter(Boolean)
    expect(bodies.length).toBeGreaterThan(0)
    for (const body of bodies) expect(body).toEqual({ error: 'pro_required' })
  })
})

describe('requireCredits: the caller\'s own key', () => {
  it('passes without a subscription and without touching Firestore', async () => {
    memory.failWhen = () => true
    const { res, next, context } = await gate(NEW_CLIENT, CHAT, { key: 'sk-user' })
    expect(next).toHaveBeenCalledOnce()
    expect(res.body).toBeUndefined()
    expect(noLookup).not.toHaveBeenCalled()
    expect(context).toMatchObject({ feature: 'chat', payer: 'user_key', charge: false })
  })

  it('passes for a subscriber with nothing left', async () => {
    await subscriberWith(0)
    expect((await gate(NEW_CLIENT, CHAT, { key: 'sk-user' })).next).toHaveBeenCalledOnce()
  })

  it('is never charged: the usage is recorded with payer user_key and the account is untouched', async () => {
    await subscriberWith(5_000_000)
    const before = memory.data('creditAccounts/u')!.usedMicroUsd
    const { context } = await gate(NEW_CLIENT, CHAT, { key: 'sk-user' })
    await recordUsage({
      context, atMs: NOW, provider: 'openai', model: 'gpt-x', inputTokens: 900, outputTokens: 100,
      reportedCostUsd: 0.25, characters: null, audioSeconds: null, failed: false,
    }, fs)
    expect(memory.data('creditAccounts/u')!.usedMicroUsd).toBe(before)
    const [id] = memory.ids('usageEvents')
    expect(memory.data(`usageEvents/${id}`)).toMatchObject({ payer: 'user_key', chargedMicroUsd: 0, feature: 'chat' })
  })

  it('the same call on Argo\'s key is charged, which is what the own-key test is compared against', async () => {
    await subscriberWith(5_000_000)
    const before = memory.data('creditAccounts/u')!.usedMicroUsd
    const { context } = await gate(NEW_CLIENT)
    await recordUsage({
      context, atMs: NOW, provider: 'venice', model: 'm', inputTokens: 900, outputTokens: 100,
      reportedCostUsd: 0.25, characters: null, audioSeconds: null, failed: false,
    }, fs)
    expect(memory.data('creditAccounts/u')!.usedMicroUsd).toBe(before + 875_000)
  })

  it('does not unlock a route whose hosted call always runs on Argo\'s key', async () => {
    const stt: CreditsGateOptions = { feature: 'transcription', ownKey: false }
    const { res, next } = await gate(NEW_CLIENT, stt, { key: 'sk-user' })
    expect(next).not.toHaveBeenCalled()
    expect(res.body.error).toBe('pro_required')
  })
})

describe('creditsGate', () => {
  it('returns a handler named requireCredits, so route-stack tests can find it', () => {
    expect(creditsGate(CHAT).name).toBe('requireCredits')
  })
})

describe('B05 tracking-only hosted AI', () => {
  it.each([['chat','user'],['summary','background'],['voice','user']] as const)(
    'passes %s without a wallet or reservation',async (feature,origin)=>{
      vi.stubEnv('ARGO_AI_BILLING','usage')
      try {
        const next=vi.fn()
        const context:UsageContext={uid:'synthetic',route:'/v1/ai/'+feature,origin}
        await usageContext.run(context,()=>runCreditsGate(request({'x-argo-ai-origin':origin},context.uid),mockRes(),next,{feature}))
        expect(next).toHaveBeenCalledOnce()
        expect(context).toMatchObject({origin,feature,payer:'argo'})
        expect(context.hold).toBeUndefined()
      } finally { vi.unstubAllEnvs() }
    })
})
