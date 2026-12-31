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
  config: { PHOTO_WORLD_MODEL: 'test-edit-model', VENICE_AI_API_KEY: 'k', VENICE_BASE_URL: 'https://venice.test/api/v1', HANDWRITING_MODEL: 'mistral-small-3-2-24b-instruct', HANDWRITING_REASONING_EFFORT: 'low' },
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

import { config } from '../config'

describe('POST /v1/ai/transcribe-handwriting', () => {
  const fetchMock = vi.fn()
  beforeEach(() => {
    fetchMock.mockReset(); vi.stubGlobal('fetch', fetchMock)
    ;(config as any).HANDWRITING_REASONING_EFFORT = 'low'
  })
  afterEach(() => { vi.unstubAllGlobals() })

  async function call(query: Record<string, string>, replyModel: string) {
    fetchMock.mockResolvedValue({ ok: true, status: 200, json: async () => ({
      model: replyModel, choices: [{ message: { content: 'Dear diary' } }] }) })
    const res = mockRes()
    await handler()({ body: Buffer.from('jpeg'), headers: { 'content-type': 'image/jpeg' }, query }, res)
    return { res, sent: JSON.parse(fetchMock.mock.calls[0][1].body) }
  }

  it('keeps builds that do not send models=server on Gemini 3.5 Flash, which they require', async () => {
    const { res, sent } = await call({ prompt: 'v2' }, 'gemini-3-5-flash')
    expect(sent.model).toBe('gemini-3-5-flash')
    expect(res.body).toMatchObject({ content: 'Dear diary', modelId: 'gemini-3-5-flash' })
  })

  it('uses the model the API is configured with for builds that send models=server', async () => {
    const { res, sent } = await call({ prompt: 'v2', models: 'server' }, 'mistral-small-3-2-24b-instruct')
    expect(sent.model).toBe('mistral-small-3-2-24b-instruct')
    expect(res.body).toMatchObject({ modelId: 'mistral-small-3-2-24b-instruct' })
  })

  it('asks for low reasoning effort, and omits it when set to off', async () => {
    expect((await call({ prompt: 'v2' }, 'gemini-3-5-flash')).sent.reasoning_effort).toBe('low')
    fetchMock.mockReset()
    ;(config as any).HANDWRITING_REASONING_EFFORT = 'off'
    expect('reasoning_effort' in (await call({ prompt: 'v2' }, 'gemini-3-5-flash')).sent).toBe(false)
  })
})

it('returns only the configured photo world model and prompt version', () => {
  const layer = (aiRouter as any).stack.find((l: any) => l.route?.path === '/photo-world')
  expect(layer.route.methods.get).toBe(true)
  const res = mockRes()
  layer.route.stack.at(-1).handle({}, res)
  expect(res.body).toEqual({ model: 'test-edit-model', promptId: 'spherical-v1' })
  expect(res.setHeader).toHaveBeenCalledWith('Cache-Control', 'no-store')
})
