import { execFileSync, spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { Pool } from 'pg'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { grant, history, periodUsage, purchasedUsage, release, settle, wallet } from './ledger'
import { MULTIPLIER } from './catalog'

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
})
