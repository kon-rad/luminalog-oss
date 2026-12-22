import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest'
import { MemoryFirestore, asFirestore } from '../../test/memoryFirestore'
import { recordUsage, usageEventFromRecord, usageEventId, usageEventIdRange } from './metering'
import { ensureCurrentPeriod } from './accounts'
import { logUsage, observeUsage, setUsageRecorder, usageContext, type UsageContext, type UsageRecord } from '../usageLog'

const T0 = Date.UTC(2026, 11, 15, 12)
const SUBSCRIBER: UsageContext = {
  uid: 'u', route: '/v1/ai/chat/', origin: 'user', operationId: 'op-1',
  feature: 'chat', payer: 'argo', tier: 'pro', charge: true,
}
function record(over: Partial<UsageRecord> = {}, context: Partial<UsageContext> = {}): UsageRecord {
  return {
    context: { ...SUBSCRIBER, ...context }, atMs: T0, provider: 'venice', model: 'deepseek-v4-1-flash-uncensored',
    inputTokens: 4000, outputTokens: 400, reportedCostUsd: 0.0035, characters: null, audioSeconds: null,
    failed: false, ...over,
  }
}

let memory: MemoryFirestore
let fs: FirebaseFirestore.Firestore
beforeEach(async () => {
  memory = new MemoryFirestore()
  fs = asFirestore(memory)
  await ensureCurrentPeriod('u', 'pro', T0, fs)
})
const used = () => memory.data('creditAccounts/u')!.usedMicroUsd
const onlyEvent = () => memory.data(`usageEvents/${memory.ids('usageEvents')[0]}`)!

describe('usage documents', () => {
  it('holds exactly the contract fields and no content', async () => {
    await recordUsage(record(), fs)
    expect(memory.ids('usageEvents')).toHaveLength(1)
    expect(onlyEvent()).toEqual({
      uid: 'u', atMs: T0, route: '/v1/ai/chat/', feature: 'chat', unit: 'tokens', personaId: null,
      origin: 'user', operationId: 'op-1',
      provider: 'venice', model: 'deepseek-v4-1-flash-uncensored', inputTokens: 4000, outputTokens: 400,
      imageCount: null, inputImageCount: null, musicTracks: null, musicSeconds: null, videoSeconds: null,
      providerCostUsd: 0.0035, costSource: 'reported', payer: 'argo', chargedMicroUsd: 12_250, tier: 'pro',
    })
  })

  it('tracks companion chat, companion voice and companion image usage per user', async () => {
    await recordUsage(
      record({ reportedCostUsd: 0.002 }, { feature: 'companion_chat', personaId: 'aria', route: '/v1/ai/chat/' }),
      fs,
    )
    await recordUsage(
      record({ reportedCostUsd: 0.003 }, { feature: 'companion_voice', personaId: 'aria', route: '/v1/ai/voice-turn/' }),
      fs,
    )
    await recordUsage(
      record(
        { model: 'grok-imagine-edit', reportedCostUsd: null, inputTokens: null, outputTokens: null, imageCount: 1, inputImageCount: 2 },
        { feature: 'companion_image', personaId: 'aria', route: '/v1/ai/companion-image/' },
      ),
      fs,
    )
    expect(memory.ids('usageEvents')).toHaveLength(3)
    const docs = memory.ids('usageEvents').map(id => memory.data(`usageEvents/${id}`)!)
    expect(docs.map(d => ({ feature: d.feature, personaId: d.personaId, unit: d.unit }))).toEqual(
      expect.arrayContaining([
        { feature: 'companion_chat', personaId: 'aria', unit: 'tokens' },
        { feature: 'companion_voice', personaId: 'aria', unit: 'tokens' },
        { feature: 'companion_image', personaId: 'aria', unit: 'images' },
      ]),
    )
    // 0.002*3.5e6 (7,000) + 0.003*3.5e6 (10,500) + 0.0346*3.5e6 (121,100) = 138,600 microUsd
    expect(used()).toBe(138_600)
  })

  it('charges the account ceil(cost x 3.5 x 1,000,000) and tracks background use', async () => {
    await recordUsage(record(), fs)
    expect(used()).toBe(12_250)
    await recordUsage(record({ reportedCostUsd: 0.001 }, { origin: 'background' }), fs)
    expect(memory.data('creditAccounts/u')).toMatchObject({ usedMicroUsd: 15_750, backgroundUsedMicroUsd: 3_500 })
  })

  it('estimates from the rate card when the provider reports no cost', async () => {
    await recordUsage(record({ reportedCostUsd: null }), fs)
    expect(onlyEvent()).toMatchObject({ costSource: 'estimated' })
    // 4000 x 0.33 + 400 x 1.32 = 1848 USD per million tokens of that mix: 0.001848 USD, x 3.5 = 6468 microUsd.
    expect(onlyEvent().chargedMicroUsd).toBe(6_468)
    expect(used()).toBe(6_468)
  })

  it('records a failed provider call with zero charge', async () => {
    await recordUsage(record({ failed: true, reportedCostUsd: 0.5 }), fs)
    expect(onlyEvent()).toMatchObject({ chargedMicroUsd: 0, providerCostUsd: null, costSource: 'unknown' })
    expect(used()).toBe(0)
  })

  it('records an unknown cost with zero charge', async () => {
    await recordUsage(record({ model: 'new-model', reportedCostUsd: null }), fs)
    expect(onlyEvent()).toMatchObject({ chargedMicroUsd: 0, costSource: 'unknown' })
    expect(used()).toBe(0)
  })

  it('never charges a request made with the caller\'s own key', async () => {
    await recordUsage(record({}, { payer: 'user_key', charge: false }), fs)
    expect(onlyEvent()).toMatchObject({ payer: 'user_key', chargedMicroUsd: 0 })
    expect(used()).toBe(0)
    // Even if a context were wrongly marked to charge, payer user_key wins.
    expect(usageEventFromRecord(record({}, { payer: 'user_key', charge: true })).chargedMicroUsd).toBe(0)
  })

  it('records but does not charge a call that did not pass the gate', async () => {
    await recordUsage(record({}, { charge: undefined, feature: undefined, tier: undefined, payer: undefined }), fs)
    expect(onlyEvent()).toMatchObject({ payer: 'argo', chargedMicroUsd: 0, feature: 'other', tier: null })
    expect(used()).toBe(0)
  })

  it('counts a legacy-cap call toward the daily cap', async () => {
    await recordUsage(record({}, { legacy: true }), fs)
    expect(memory.data('creditAccounts/u')).toMatchObject({ legacyDayKey: '2026-12-15', legacyDayMicroUsd: 12_250 })
  })
})

describe('usage ids', () => {
  it('sort newest first within a user', () => {
    const older = usageEventId('u', T0)
    const newer = usageEventId('u', T0 + 1)
    expect(newer < older).toBe(true)
  })
  it('bound a page to one user and to events strictly before the cursor', () => {
    const all = usageEventIdRange('u')
    const page = usageEventIdRange('u', T0)
    for (const id of [usageEventId('u', T0 - 1), usageEventId('u', T0), usageEventId('u', T0 + 1)]) {
      expect(id >= all.from && id < all.to).toBe(true)
    }
    expect(usageEventId('u', T0 - 1) >= page.from).toBe(true)
    expect(usageEventId('u', T0) >= page.from).toBe(false)
    expect(usageEventId('uu', T0) >= all.from && usageEventId('uu', T0) < all.to).toBe(false)
  })
})

describe('metering never breaks the request it measures', () => {
  let err: { mockRestore: () => void }
  beforeEach(() => { err = vi.spyOn(console, 'error').mockImplementation(() => {}) })
  afterEach(() => { err.mockRestore(); setUsageRecorder(null) })

  it('recordUsage resolves when every Firestore operation fails', async () => {
    memory.failWhen = () => true
    await expect(recordUsage(record(), fs)).resolves.toBeUndefined()
    expect(console.error).toHaveBeenCalled()
  })

  it('still charges when only the usage document write fails, and the reverse leaves the document', async () => {
    memory.failWhen = (_op, path) => path.startsWith('usageEvents/')
    await recordUsage(record(), fs)
    expect(used()).toBe(12_250)
    memory.failWhen = (op) => op === 'transaction'
    await recordUsage(record({ atMs: T0 + 5 }), fs)
    expect(used()).toBe(12_250)
    expect(memory.ids('usageEvents')).toHaveLength(1)
  })

  it('a provider response is returned unchanged while the usage write is failing', async () => {
    memory.failWhen = () => true
    const pending: Promise<void>[] = []
    setUsageRecorder(r => { pending.push(recordUsage(r, fs)) })
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    const body = await usageContext.run({ ...SUBSCRIBER }, async () => {
      const response = observeUsage(new Response(JSON.stringify({
        model: 'm', choices: [{ message: { content: 'reply' } }], usage: { prompt_tokens: 1, completion_tokens: 1 }, cost: { usd: 0.01 },
      })), 'venice', 'm', false)
      return response.json()
    })
    log.mockRestore()
    expect((body as any).choices[0].message.content).toBe('reply')
    expect(pending).toHaveLength(1)
    await expect(Promise.all(pending)).resolves.toBeDefined()
  })

  it('a recorder that throws does not reach the caller', () => {
    setUsageRecorder(() => { throw new Error('recorder down') })
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    expect(() => usageContext.run({ ...SUBSCRIBER }, () => logUsage('venice', 'm', { usage: {}, cost: { usd: 1 } }))).not.toThrow()
    log.mockRestore()
  })

  it('logUsage does not wait for the usage write', async () => {
    let release!: () => void
    const slow = new Promise<void>(resolve => { release = resolve })
    let finished = false
    setUsageRecorder(() => { void slow.then(() => { finished = true }) })
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    usageContext.run({ ...SUBSCRIBER }, () => logUsage('venice', 'm', { cost: { usd: 1 } }))
    log.mockRestore()
    expect(finished).toBe(false) // the call returned while the write was still pending
    release()
    await slow
  })
})

describe('what reaches the recorder', () => {
  afterEach(() => setUsageRecorder(null))

  it('is counts and cost only: no prompt, reply or journal text', async () => {
    const seen: UsageRecord[] = []
    setUsageRecorder(r => { seen.push(r) })
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    await usageContext.run({ ...SUBSCRIBER }, async () => {
      const response = observeUsage(new Response(JSON.stringify({
        model: 'model-a', choices: [{ message: { content: 'a private reply about my journal' } }],
        usage: { prompt_tokens: 12, completion_tokens: 3, total_tokens: 15 }, cost: { usd: 0.002 },
      })), 'venice', 'requested', false)
      await response.json()
    })
    log.mockRestore()
    expect(seen).toHaveLength(1)
    expect(seen[0]).toMatchObject({ provider: 'venice', model: 'model-a', inputTokens: 12, outputTokens: 3, reportedCostUsd: 0.002, failed: false })
    await recordUsage(seen[0], fs)
    const stored = JSON.stringify([...memory.docs.entries()])
    expect(stored).not.toContain('private')
    expect(stored).not.toContain('journal')
  })

  it('marks a failed upstream response as failed', async () => {
    const seen: UsageRecord[] = []
    setUsageRecorder(r => { seen.push(r) })
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    usageContext.run({ ...SUBSCRIBER }, () => { observeUsage(new Response('nope', { status: 503 }), 'venice', 'm', false) })
    log.mockRestore()
    expect(seen[0]).toMatchObject({ failed: true, model: 'm', reportedCostUsd: null })
  })

  it('does nothing outside a request context', () => {
    const recorder = vi.fn()
    setUsageRecorder(recorder)
    logUsage('venice', 'm', { cost: { usd: 1 } })
    expect(recorder).not.toHaveBeenCalled()
  })
})
