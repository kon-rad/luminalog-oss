import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'

// Same minimal-mock approach as `dailyEncouragements.route.test.ts`: `ai.ts`
// pulls in a wide service graph purely to be importable, none of which
// matters here.
const chatCompletion = vi.fn()

vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: (req: any, _res: any, next: any) => { req.uid = 'u'; next() },
  db: { collection: () => ({ doc: () => ({ async get() { return { exists: false } } }) }) },
}))
vi.mock('../config', () => ({
  config: { VENICE_AI_API_KEY: 'k', VENICE_BASE_URL: 'https://venice.test/api/v1' },
  enforceAiConsentEnabled: () => false,
  chainEnabled: () => false,
}))
vi.mock('firebase-admin', () => ({
  default: {
    firestore: { FieldValue: { serverTimestamp: () => ({ __serverTimestamp: true }) } },
  },
}))
vi.mock('../services/aiClient', () => ({
  chatCompletion: (...args: any[]) => chatCompletion(...args),
  transcribeAudio: vi.fn(),
  streamToBuffer: vi.fn(),
  activeChatModel: () => 'mock-model',
}))
vi.mock('../services/audioExtractor', () => ({ extractAudio: vi.fn() }))
vi.mock('@aws-sdk/client-s3', () => ({
  S3Client: class { send() { return Promise.resolve() } },
  GetObjectCommand: class {},
  PutObjectCommand: class {},
}))
vi.mock('../services/chain/soulService', () => ({
  ensureSoulMinted: vi.fn(),
  refreshSoulImage: vi.fn(),
}))
vi.mock('../services/constellation/constellationService', () => ({
  updateConstellationForDay: vi.fn(),
}))
vi.mock('../services/unsplashService', () => ({ searchPhoto: vi.fn() }))
vi.mock('../services/humeService', () => ({ scoreText: vi.fn() }))

import { aiRouter } from './ai'

function handler() {
  const layer = (aiRouter as any).stack.find((l: any) => l.route?.path === '/transcribe-handwriting')
  const stack = layer.route.stack
  return stack[stack.length - 1].handle as (req: any, res: any) => Promise<void>
}

function mockRes() {
  const res: any = { statusCode: 200, body: undefined }
  res.status = (c: number) => { res.statusCode = c; return res }
  res.json = (p: any) => { res.body = p; return res }
  res.setHeader = vi.fn()
  return res
}

describe('POST /v1/ai/transcribe-handwriting', () => {
  const fetchMock = vi.fn()
  beforeEach(() => { fetchMock.mockReset(); vi.stubGlobal('fetch', fetchMock) })
  afterEach(() => { vi.unstubAllGlobals() })

  it('asks Gemini for low reasoning effort so a page is not billed for thousands of hidden tokens', async () => {
    fetchMock.mockResolvedValue({ ok: true, status: 200, json: async () => ({
      model: 'gemini-3-5-flash', choices: [{ message: { content: 'Dear diary' } }] }) })
    const res = mockRes()
    await handler()({ body: Buffer.from('jpeg'), headers: { 'content-type': 'image/jpeg' }, query: { prompt: 'v2' } }, res)
    const sent = JSON.parse(fetchMock.mock.calls[0][1].body)
    expect(sent.model).toBe('gemini-3-5-flash')
    expect(sent.reasoning_effort).toBe('low')
    expect(res.body).toMatchObject({ content: 'Dear diary', modelId: 'gemini-3-5-flash' })
  })
})
