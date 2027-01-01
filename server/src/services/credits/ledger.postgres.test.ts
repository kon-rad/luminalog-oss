import { execFileSync, spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { Pool } from 'pg'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { reserveVideo, finishVideo, reserveImage, imageStatus, finishImage, grant, history, periodUsage, purchasedUsage, release, settle, wallet } from './ledger'
import { MULTIPLIER } from './catalog'

import { MemoryFirestore, asFirestore } from '../../test/memoryFirestore'
import { revenueCatWebhookHandler, computeEntitlement } from '../../routes/revenuecat'

vi.mock('../../config', () => ({config:{REVENUECAT_WEBHOOK_SECRET:'synthetic'}}))
vi.mock('../../middleware/firebaseAuth', () => ({db:{},firebaseAuth:vi.fn()}))
vi.mock('../posthog',async()=>({...await vi.importActual<object>('../posthog'),capturePostHog:vi.fn()}))

let pool: Pool
vi.mock('../../db/journalDb', () => ({ journalPool: () => pool }))

// Disposable cluster with a private Unix socket. Never use an application database.
// Linux packages often keep the server binaries outside PATH.
const config = spawnSync('pg_config', ['--bindir'], { encoding: 'utf8' })
function binary(name: string) {
  if (spawnSync(name, ['--version']).status === 0) return name
  return config.status === 0 ? config.stdout.trim() + '/' + name : name
}
const initdb = binary('initdb')
const pgCtl = binary('pg_ctl')
const supported = process.getuid?.() !== 0 &&
  [initdb, pgCtl].every(cmd => spawnSync(cmd, ['--version']).status === 0)
describe.skipIf(!supported)('credit ledger on temporary PostgreSQL', () => {
  let dir: string
  let started = false
  beforeAll(async () => {
    vi.stubEnv('ARGO_AI_STORE_ENV', 'SANDBOX')
    dir = mkdtempSync('/tmp/argo-ledger-')
    execFileSync(initdb, ['-D', dir + '/data', '-U', 'tester', '-A', 'trust', '--no-sync', '--locale=C'])
    execFileSync(pgCtl, ['-D', dir + '/data', '-l', dir + '/postgres.log', '-o',
      "-c listen_addresses='' -k " + dir + " -p 5432", '-w', 'start'])
    started = true
    pool = new Pool({ host: dir, port: 5432, user: 'tester', database: 'postgres', ssl: false })
    await pool.query(readFileSync('migrations/journal/0009_ai_billing.sql', 'utf8'))
  }, 30000)
  afterAll(async () => {
    vi.unstubAllEnvs()
    await pool?.end()
    if (started) execFileSync(pgCtl, ['-D', dir + '/data', '-m', 'fast', '-w', 'stop'])
    if (dir) rmSync(dir, { recursive: true, force: true })
  })

  it('measures real usage without a debit and isolates users, months, failures and personal keys', async () => {
    const uid = 'measure'
    const now = new Date('2026-12-20T10:00:00Z')
    const record = {
      context: { uid, route: '/v1/ai/chat', feature: 'chat', origin: 'user' as const },
      atMs: now.getTime(), provider: 'test', model: 'test', reportedCostUsd: 0.01,
      characters: null, audioSeconds: null, inputTokens: null, outputTokens: null, failed: false,
    }
    await settle(record)
    await settle({ ...record, context: { ...record.context, origin: 'background' } })
    await settle({ ...record, failed: true })
    await settle({ ...record, context: { ...record.context, payer: 'user_key' } })
    await settle({ ...record, atMs: Date.UTC(2026, 10, 30) })
    expect(await periodUsage(uid, now)).toMatchObject({ manual: 3.5, automatic: 3.5 })
    expect(await periodUsage('other', now)).toMatchObject({ manual: 0, automatic: 0 })
    expect((await history(uid, 10, undefined, true)).reduce((n, r) => n + r.credits, 0)).toBe(10.5)
    expect((await wallet(uid)).usedCredits).toBe(0)
  })

  const manual = { feature: 'chat', background: false }
  const automatic = { feature: 'summary', background: true }
  const pack = (uid: string, amount: number) => ({
    app_user_id: uid, product_id: 'com.luminalog.ai.' + amount, transaction_id: uid,
    type: 'NON_RENEWING_PURCHASE', store: 'APP_STORE', environment: 'SANDBOX', event_timestamp_ms: Date.now(),
  })
  async function charge(uid: string, hold: string, credits: number, failed = false) {
    await settle({
      context: { uid, route: '/v1/ai/chat', feature: 'chat', origin: 'user', payer: 'argo', hold },
      atMs: Date.now(), provider: 'test', model: 'test', reportedCostUsd: credits / (100 * MULTIPLIER),
      characters: null, audioSeconds: null, inputTokens: null, outputTokens: null, failed,
    })
    await release(uid, hold)
  }

  it('admits only one last-credit request and records no debit for a failed retry', async () => {
    const uid = 'last'
    const first = await wallet(uid, undefined, manual)
    await charge(uid, first.hold!, 29)
    expect((await wallet(uid)).remainingCredits).toBe(1)
    const attempts = await Promise.all([1, 2, 3].map(() => wallet(uid, undefined, manual)))
    const admitted = attempts.filter(a => a.hold)
    expect(admitted).toHaveLength(1)
    expect((await wallet(uid)).remainingCredits).toBe(0)
    await charge(uid, admitted[0].hold!, 1, true)
    expect((await wallet(uid)).remainingCredits).toBe(1)
    const retry = await wallet(uid, undefined, manual)
    await charge(uid, retry.hold!, 5)
    expect((await wallet(uid, undefined, manual)).hold).toBeUndefined()
    expect((await wallet(uid)).remainingCredits).toBe(0)
    expect((await history(uid, 10, undefined)).reduce((n, row) => n + row.credits, 0)).toBe(30)
  })

  it.each([300, 1000])('restores access with a %i pack and processes replays and refunds once', async amount => {
    const uid = 'pack-' + amount
    const event = pack(uid, amount)
    const first = await wallet(uid, undefined, manual)
    await charge(uid, first.hold!, 30)
    expect((await wallet(uid, undefined, manual)).hold).toBeUndefined()
    await grant({ ...event, environment: 'PRODUCTION' })
    expect((await wallet(uid)).remainingCredits).toBe(0)
    await Promise.all([grant(event), grant(event)])
    expect((await wallet(uid)).remainingCredits).toBe(amount)
    expect((await wallet(uid, undefined, automatic)).hold).toBeUndefined()
    const retry = await wallet(uid, undefined, manual)
    expect(retry.hold).toBeTruthy()
    await release(uid, retry.hold!)
    const refund = { ...event, type: 'CANCELLATION' }
    await grant(refund)
    await grant(refund)
    expect((await wallet(uid)).remainingCredits).toBe(0)
    expect((await wallet(uid, undefined, manual)).hold).toBeUndefined()
  })

  it.each([['pro', 600], ['max', 2200]] as const)('protects the %s reserve and purchased balance', async (sku, total) => {
    const now = Date.now()
    await grant({ ...pack(sku, 300), product_id: 'com.luminalog.' + sku + '.monthly' + (sku === 'pro' ? '.v2' : ''),
      transaction_id: sku + '-plan', purchased_at_ms: now - 1000, expiration_at_ms: now + 60000, type: 'INITIAL_PURCHASE' })
    expect((await wallet(sku)).remainingCredits).toBe(total)
    await grant(pack(sku, 300))
    const hold = await wallet(sku, undefined, manual)
    await charge(sku, hold.hold!, total * 0.85)
    expect((await wallet(sku, undefined, automatic)).hold).toBeUndefined()
    expect((await wallet(sku)).remainingCredits).toBe(total * 0.15 + 300)
    const last = await wallet(sku, undefined, manual)
    await charge(sku, last.hold!, total * 0.15 + 1)
    const current = await wallet(sku)
    expect(current).toMatchObject({ remainingCredits: 299, purchasedCredits: 299 })
    expect(await purchasedUsage(sku, current.periodStartMs, current.resetsAtMs)).toBe(1)
    expect(await purchasedUsage(sku, 0, now - 1000)).toBe(0)
    expect(await purchasedUsage('different-account', current.periodStartMs, current.resetsAtMs)).toBe(0)
  })

  it('allows retry after cancellation but prevents replay after a successful debit', async () => {
    const uid = 'replay'
    const request = { ...manual, operation: 'one-action' }
    const pending = await wallet(uid, undefined, request)
    await expect(wallet(uid, undefined, request)).rejects.toMatchObject({ code: '23505' })
    await release(uid, pending.hold!)
    const retry = await wallet(uid, undefined, request)
    await charge(uid, retry.hold!, 0.25)
    await expect(wallet(uid, undefined, request)).rejects.toMatchObject({ code: '23505' })
    expect((await wallet(uid)).remainingCredits).toBe(29.75)
    expect((await wallet('another-account', undefined, request)).hold).toBeTruthy()
  })

  it('retains a pack across expiration and ignores replay of the expired plan', async () => {
    const uid = 'expiry'
    const now = Date.now()
    const plan = { ...pack(uid, 300), product_id: 'com.luminalog.pro.monthly.v2',
      transaction_id: 'plan-expiry', type: 'INITIAL_PURCHASE', event_timestamp_ms: now - 500,
      purchased_at_ms: now - 1000, expiration_at_ms: now + 60000 }
    await grant(plan)
    await grant(pack(uid, 300))
    const request = await wallet(uid, undefined, manual)
    await charge(uid, request.hold!, 600)
    expect((await wallet(uid)).remainingCredits).toBe(300)
    await grant({ ...plan, type: 'EXPIRATION', expiration_at_ms: now, event_timestamp_ms: now })
    await grant(plan)
    expect(await wallet(uid)).toMatchObject({
      tier: 'free', allowanceCredits: 10, remainingCredits: 310, purchasedCredits: 300,
    })
  })
  it.each(['APP_STORE', 'RC_BILLING'])('keeps Max until a deferred downgrade renews on %s', async store => {
    const uid = 'downgrade-' + store
    const now = Date.now()
    const max = { ...pack(uid, 300), store, type: 'INITIAL_PURCHASE', transaction_id: uid + '-max',
      product_id: 'com.luminalog.max.monthly', purchased_at_ms: now - 5000,
      event_timestamp_ms: now - 4900, expiration_at_ms: now + 60000 }
    await grant(max)
    await grant(pack(uid, 300))
    const req = await wallet(uid, undefined, manual)
    await charge(uid, req.hold!, 12)
    await grant({ ...max, type: 'PRODUCT_CHANGE', event_timestamp_ms: now - 1500,
      new_product_id: 'com.luminalog.pro.monthly.v2' })
    await grant({ ...max, type: 'CANCELLATION', cancel_reason: 'UNSUBSCRIBE', event_timestamp_ms: now - 500 })
    expect(await wallet(uid)).toMatchObject({ tier: 'pro_plus', remainingCredits: 2488, purchasedCredits: 300 })
    const renewal = { ...max, type: 'RENEWAL', transaction_id: uid + '-pro',
      product_id: 'com.luminalog.pro.monthly.v2', purchased_at_ms: now + 60000,
      expiration_at_ms: now + 120000, event_timestamp_ms: now + 60001 }
    const clock = vi.spyOn(Date, 'now').mockReturnValue(now + 60002)
    try {
      await grant(renewal)
      await grant(renewal)
      await grant({ ...max, type: 'EXPIRATION', event_timestamp_ms: now + 60002 })
      expect(await wallet(uid)).toMatchObject({ tier: 'pro', remainingCredits: 900, purchasedCredits: 300, usedCredits: 0 })
    } finally {
      clock.mockRestore()
    }
  })

  it('B02 reconciles before callback, renews, upgrades and refunds without a second grant', async () => {
    const uid = 'sandbox-web'
    const now = Date.now()
    const plan = { ...pack(uid, 300), store: 'RC_BILLING', product_id: 'com.luminalog.pro.monthly.v2',
      transaction_id: 'start', type: 'INITIAL_PURCHASE', event_timestamp_ms: now - 900,
      purchased_at_ms: now - 1000, expiration_at_ms: now + 60000 }
    const receipt = { productId: plan.product_id, purchasedAtMs: plan.purchased_at_ms, proExpiresAtMs: plan.expiration_at_ms }
    expect((await wallet(uid, receipt)).tier).toBe('pro')
    await Promise.all([grant(plan), grant(plan)])
    expect(Number((await pool.query('SELECT sum(amount) AS total FROM ai_grant WHERE uid=$1',[uid])).rows[0].total)).toBe(600)
    const renewal = { ...plan, type: 'RENEWAL', transaction_id: 'renew', purchased_at_ms: now - 700,
      expiration_at_ms: now + 120000, event_timestamp_ms: now - 600 }
    await grant(renewal)
    await grant(renewal)
    expect((await wallet(uid)).resetsAtMs).toBe(renewal.expiration_at_ms)
    const max = { ...renewal, product_id: 'com.luminalog.max.monthly', transaction_id: 'upgrade',
      purchased_at_ms: now - 500, event_timestamp_ms: now - 400 }
    await grant(max)
    expect(await wallet(uid)).toMatchObject({ tier:'pro_plus', allowanceCredits:2200 })
    const refund = { ...max, type:'CANCELLATION', cancel_reason:'CUSTOMER_SUPPORT', event_timestamp_ms:now - 100 }
    await grant(refund)
    await grant(refund)
    expect(await wallet(uid,receipt)).toMatchObject({ tier:'free', allowanceCredits:10 })
  })

  it.each([300,1000])('B03 keeps %i credits with the original account and reverses once', async amount => {
    const uid = 'web-pack-' + amount
    const event = { ...pack(uid, amount), store:'RC_BILLING' }
    await Promise.all([grant(event),grant(event)])
    await grant({...event,app_user_id:'other'})
    expect((await wallet('other')).purchasedCredits).toBe(0)
    expect(await wallet(uid)).toMatchObject({tier:'free',purchasedCredits:amount})
    const refund = {...event,type:'CANCELLATION'}
    await grant(refund)
    await grant(refund)
    expect((await wallet(uid)).purchasedCredits).toBe(0)
  })

  it.each(['monthly','yearly'])('B02 honors legacy %s through expiry then Free', async interval => {
    const uid = 'old-'+interval
    const receipt = { productId:'com.luminalog.pro.'+interval, proExpiresAtMs:Date.now()+60000 }
    expect((await wallet(uid,receipt)).legacy).toBe(true)
    expect(await wallet(uid,{...receipt,proExpiresAtMs:Date.now()-1})).toMatchObject({tier:'free',allowanceCredits:10})
  })
  it('B02 verifies sandbox webhook to entitlement and wallet, including a duplicate and refund', async () => {
    const memory = new MemoryFirestore()
    const uid = 'sandbox-callback'
    const now = Date.now()
    const event = { ...pack(uid, 300), id:'checkout', type:'INITIAL_PURCHASE', store:'RC_BILLING',
      product_id:'com.luminalog.pro.monthly.v2', entitlement_ids:['pro'], purchased_at_ms:now-5000,
      event_timestamp_ms:now-4000, expiration_at_ms:now+60000 }
    async function send(payload:typeof event) {
      const res:any={json:vi.fn(),status:vi.fn().mockReturnThis()}
      await revenueCatWebhookHandler({headers:{authorization:'synthetic'},body:{event:payload}} as any,res,asFirestore(memory))
      expect(res.json).toHaveBeenCalledWith({ok:true})
    }
    vi.stubEnv('ARGO_AI_BILLING','shadow')
    try {
      await send(event)
      await send(event)
      const account = () => computeEntitlement(memory.data('users/'+uid),now)
      expect(account().isPro).toBe(true)
      expect((await wallet(uid)).remainingCredits).toBe(600)
      const renewal={...event,id:'renewal',transaction_id:'new-cycle',type:'RENEWAL',
        purchased_at_ms:now-3000,event_timestamp_ms:now-2000,expiration_at_ms:now+120000}
      await send(renewal)
      expect(account().expiresAt).toBe(new Date(renewal.expiration_at_ms).toISOString())
      const refund={...renewal,id:'refund',type:'CANCELLATION',cancel_reason:'CUSTOMER_SUPPORT',event_timestamp_ms:now-1000}
      await send(refund)
      await send(refund)
      expect(account().isPro).toBe(false)
      expect((await wallet(uid)).tier).toBe('free')
    } finally { vi.unstubAllEnvs() }
  })

  it('debits a Premium clip once and releases failed clips without touching image holds', async () => {
    const uid = 'video-user'
    await wallet(uid)
    const a = await reserveVideo(uid,'test',1.125)
    expect((await reserveVideo(uid,'test',1.125)).state).toBe('pending')
    expect(await finishImage(uid,a.id!)).toBe(false)
    expect(await finishVideo('other',a.id!,2)).toBe(false)
    await Promise.all([finishVideo(uid,a.id!,2),finishVideo(uid,a.id!,2)])
    expect((await reserveVideo(uid,'test',1.125)).state).toBe('paid')
    const b = await reserveVideo(uid,'cancel',2)
    await finishVideo(uid,b.id!)
    expect((await wallet(uid)).remainingCredits).toBe(28.875)
    expect((await reserveVideo(uid,'large',29)).state).toBe('insufficient')
  })

  it('reserves the full image cost, settles once and fences failures and expired retries', async () => {
    const uid = 'image-user'
    await wallet(uid)
    const race = await Promise.all(Array.from({length:6},()=>reserveImage(uid,'same',14)))
    expect(race.filter(x=>x.id)).toHaveLength(1)
    const id = race.find(x=>x.id)!.id!
    const other = await reserveImage(uid,'other',14)
    expect((await reserveImage(uid,'third',3.5)).state).toBe('insufficient')
    expect(await finishImage('another',id)).toBe(false)
    const receipt = {model:'firered-image-edit',inputs:2,usd:0.04}
    expect(await Promise.all(Array.from({length:12},()=>finishImage(uid,id,receipt)))).toEqual(Array(12).fill(true))
    expect(await imageStatus(uid,'same')).toBe('paid')
    expect(await imageStatus('another','same')).toBe('unknown')
    expect((await reserveImage(uid,'same',14)).state).toBe('paid')
    await finishImage(uid,other.id!)
    expect((await reserveImage(uid,'other',14)).state).toBe('failed')
    const timeout = await reserveImage(uid,'timeout',14)
    await pool.query('UPDATE ai_hold SET expires=now() WHERE id=$1',[timeout.id])
    expect(await finishImage(uid,timeout.id!,receipt)).toBe(false)
    expect((await reserveImage(uid,'timeout',14)).state).toBe('failed')
    expect((await wallet(uid)).remainingCredits).toBe(16)
    expect((await pool.query('SELECT * FROM ai_usage WHERE uid=$1',[uid])).rows).toHaveLength(1)
  })
})
