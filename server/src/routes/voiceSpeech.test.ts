import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'

let selection: { provider?: string; key?: string; model?: string } = {}

vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: function firebaseAuth(req: any, _res: any, next: any) { req.uid = 'u'; next() },
}))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: function requireAiConsent(_r: any, _res: any, next: any) { next() } }))
vi.mock('../config', () => ({ config: { VENICE_AI_API_KEY: 'k', VENICE_BASE_URL: 'https://venice.test/api/v1' } }))
vi.mock('../services/aiSelection', () => ({ aiSelection: { getStore: () => selection } }))

import {
  voiceSpeechHandler,
  voiceSpeechRouter,
  resetVoiceSpeechLimits,
  allowVoiceSpeech,
  VOICE_SPEECH_MAX_PER_WINDOW,
} from './voiceSpeech'
import { setUsageRecorder, usageContext } from '../services/usageLog'
import { chargeMicroUsdForCost, resolveProviderCost } from '../services/credits/catalog'

function mockRes() {
  const res: any = { statusCode: 200, headers: {} as Record<string, string> }
  res.status = vi.fn((c: number) => { res.statusCode = c; return res })
  res.json = vi.fn((b: any) => { res.body = b; return res })
  res.send = vi.fn((b: any) => { res.sent = b; return res })
  res.setHeader = vi.fn((k: string, v: string) => { res.headers[k] = v })
  return res
}

const req = (body: any) => ({ uid: 'u', body }) as any

describe('POST /v1/ai/voice-speech', () => {
  let logs: any[]
  const fetchMock = vi.fn()

  beforeEach(() => {
    selection = {}
    resetVoiceSpeechLimits()
    logs = []
    vi.spyOn(console, 'log').mockImplementation((line: any) => { logs.push(JSON.parse(line)) })
    fetchMock.mockReset()
    vi.stubGlobal('fetch', fetchMock)
  })
  afterEach(() => { vi.restoreAllMocks(); vi.unstubAllGlobals() })

  it('requires sign-in, a subscription with allowance, and AI consent', () => {
    const names = (voiceSpeechRouter as any).stack[0].route.stack.map((l: any) => l.name)
    expect(names).toEqual(['firebaseAuth', 'requireCredits', 'requireAiConsent', 'voiceSpeechHandler'])
  })

  it('asks hosted Kokoro for the chosen voice and returns its PCM', async () => {
    const pcm = new Uint8Array(48_000) // one second at 24 kHz, 16-bit mono
    fetchMock.mockResolvedValue({ ok: true, status: 200, arrayBuffer: async () => pcm.buffer })
    const res = mockRes()
    await voiceSpeechHandler(req({ text: 'Hello there.', voice: 'af_heart' }), res)

    const [url, init] = fetchMock.mock.calls[0]
    expect(url).toBe('https://venice.test/api/v1/audio/speech')
    expect(JSON.parse(init.body)).toEqual({ model: 'tts-kokoro', voice: 'af_heart', input: 'Hello there.', response_format: 'pcm' })
    expect(res.statusCode).toBe(200)
    expect(res.headers['Content-Type']).toBe('audio/pcm')
    expect(res.headers['X-Audio-Sample-Rate']).toBe('24000')
    expect(res.sent.length).toBe(48_000)
  })

  it('hands the durable usage record a character count, priced per character, and never the text', async () => {
    fetchMock.mockResolvedValue({ ok: true, status: 200, arrayBuffer: async () => new Uint8Array(48_000).buffer })
    const seen: any[] = []
    setUsageRecorder(r => { seen.push(r) })
    try {
      await usageContext.run({ uid: 'u', route: '/v1/ai/voice-speech/' }, () =>
        voiceSpeechHandler(req({ text: 'Hello there.', voice: 'af_heart' }), mockRes()))
    } finally {
      setUsageRecorder(null)
    }
    expect(seen).toHaveLength(1)
    expect(seen[0]).toMatchObject({ provider: 'venice', model: 'tts-kokoro', characters: 12, failed: false })
    expect(JSON.stringify(seen[0])).not.toContain('Hello')
    // 12 characters at USD 3.50 per million, times 3.5, rounded up to a whole microUsd.
    expect(chargeMicroUsdForCost(resolveProviderCost(seen[0]).providerCostUsd)).toBe(147)
  })

  it('records a failed speech call as failed, so it is not charged', async () => {
    fetchMock.mockResolvedValue({ ok: false, status: 500, arrayBuffer: async () => new ArrayBuffer(0) })
    const seen: any[] = []
    setUsageRecorder(r => { seen.push(r) })
    try {
      await usageContext.run({ uid: 'u', route: '/v1/ai/voice-speech/' }, () =>
        voiceSpeechHandler(req({ text: 'Hello there.', voice: 'af_heart' }), mockRes()))
    } finally {
      setUsageRecorder(null)
    }
    expect(seen[0]).toMatchObject({ failed: true })
  })

  it('logs counts for the request and never the text', async () => {
    fetchMock.mockResolvedValue({ ok: true, status: 200, arrayBuffer: async () => new Uint8Array(48_000).buffer })
    await voiceSpeechHandler(req({ text: 'A private sentence.', voice: 'bf_emma' }), mockRes())

    expect(logs).toHaveLength(1)
    expect(logs[0]).toMatchObject({
      event: 'voice_speech', uid: 'u', provider: 'venice', model: 'tts-kokoro', voice: 'bf_emma',
      chars: 19, status: 200, audioBytes: 48_000, audioSeconds: 1,
    })
    expect(logs[0].costUsdEstimate).toBeCloseTo(19 * 3.5 / 1_000_000, 12)
    expect(JSON.stringify(logs[0])).not.toContain('private')
  })

  it('records optional personaId on the durable usage context without logging text', async () => {
    fetchMock.mockResolvedValue({ ok: true, status: 200, arrayBuffer: async () => new Uint8Array(48_000).buffer })
    const seen: any[] = []
    setUsageRecorder(r => { seen.push(r) })
    try {
      await usageContext.run({ uid: 'u', route: '/v1/ai/voice-speech/' }, () =>
        voiceSpeechHandler(req({ text: 'Welcome back.', voice: 'bm_fable', personaId: 'aristotle' }), mockRes()))
    } finally {
      setUsageRecorder(null)
    }
    expect(seen).toHaveLength(1)
    expect(seen[0].context.personaId).toBe('aristotle')
    expect(logs[0]).toMatchObject({ personaId: 'aristotle', voice: 'bm_fable', chars: 13, status: 200 })
    expect(JSON.stringify(seen[0])).not.toContain('Welcome')
  })

  it('rejects an unknown voice, malformed personaId, and over-long text without calling upstream', async () => {
    const a = mockRes()
    await voiceSpeechHandler(req({ text: 'Hi', voice: 'someone_else' }), a)
    const b = mockRes()
    await voiceSpeechHandler(req({ text: 'x'.repeat(601), voice: 'af_heart' }), b)
    const c = mockRes()
    await voiceSpeechHandler(req({ text: 'Hi', voice: 'af_heart', personaId: '../secret' }), c)
    expect(a.statusCode).toBe(400)
    expect(b.statusCode).toBe(400)
    expect(c.statusCode).toBe(400)
    expect(fetchMock).not.toHaveBeenCalled()
  })

  it('refuses a user on another provider or their own key, and allows a managed Venice model', async () => {
    for (const custom of [{ provider: 'openai', key: 'sk' }, { provider: 'together' }, { key: 'sk' }]) {
      selection = custom
      const res = mockRes()
      await voiceSpeechHandler(req({ text: 'Hi', voice: 'af_heart' }), res)
      expect(res.statusCode).toBe(409)
    }
    expect(fetchMock).not.toHaveBeenCalled()

    selection = { provider: 'venice', model: 'some-venice-model' }
    fetchMock.mockResolvedValue({ ok: true, status: 200, arrayBuffer: async () => new Uint8Array(4).buffer })
    const res = mockRes()
    await voiceSpeechHandler(req({ text: 'Hi', voice: 'af_heart' }), res)
    expect(res.statusCode).toBe(200)
  })

  it('answers 502 and logs the upstream status when Venice fails', async () => {
    fetchMock.mockResolvedValue({ ok: false, status: 500, arrayBuffer: async () => new ArrayBuffer(0) })
    const res = mockRes()
    await voiceSpeechHandler(req({ text: 'Hi', voice: 'af_heart' }), res)
    expect(res.statusCode).toBe(502)
    expect(logs[0]).toMatchObject({ status: 500, audioBytes: 0, costUsdEstimate: 0 })
  })

  it('answers 502 when Venice times out', async () => {
    fetchMock.mockRejectedValue(new Error('timeout'))
    const res = mockRes()
    await voiceSpeechHandler(req({ text: 'Hi', voice: 'af_heart' }), res)
    expect(res.statusCode).toBe(502)
    expect(logs[0].status).toBe(504)
  })

  it('caps requests per user in a ten minute window', async () => {
    for (let i = 0; i < VOICE_SPEECH_MAX_PER_WINDOW; i++) expect(allowVoiceSpeech('u', 1_000 + i)).toBe(true)
    expect(allowVoiceSpeech('u', 2_000)).toBe(false)
    expect(allowVoiceSpeech('other', 2_000)).toBe(true)
    expect(allowVoiceSpeech('u', 1_000 + 10 * 60_000 + 100)).toBe(true)

    const res = mockRes()
    resetVoiceSpeechLimits()
    for (let i = 0; i < VOICE_SPEECH_MAX_PER_WINDOW; i++) allowVoiceSpeech('u')
    await voiceSpeechHandler(req({ text: 'Hi', voice: 'af_heart' }), res)
    expect(res.statusCode).toBe(429)
    expect(fetchMock).not.toHaveBeenCalled()
  })
})
