import { _setVaultCatalogForTests } from './vault/accountBackend'
import { vaultStoreWith } from './vault/vaultFixture'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import express from 'express'
import { createServer, type Server } from 'node:http'
import type { AddressInfo } from 'node:net'

vi.mock('../config', () => ({ config: {
  AI_PROVIDER: 'morpheus', MORPHEUS_API_KEY: 'managed-m', MORPHEUS_CHAT_MODEL: 'managed-model',
  MORPHEUS_CHAT_MODEL_FALLBACKS: 'fallback-a,fallback-b', VENICE_AI_API_KEY: 'managed-v',
  TOGETHER_AI_API_KEY: 'managed-t', TOGETHER_WHISPER_MODEL: 'whisper',
} }))
vi.mock('../middleware/firebaseAuth', () => ({ firebaseAuth: (req: any, res: any, next: any) => {
  if (req.headers.authorization !== 'Bearer user') { res.sendStatus(401); return }
  req.uid = 'user'; next()
}, db: { collection: () => ({ doc: () => ({}) }), getAll: async () => [{ data: () => ({ userId: 'user' }) }] } }))
// The credits gate has its own tests; here it passes, so these stay about provider selection.
vi.mock('../middleware/requireCredits', () => ({ creditsGate: () => function requireCredits(_req: any, _res: any, next: any) { next() } }))
vi.mock('../middleware/requireAiConsent', () => ({ requireAiConsent: (req: any, res: any, next: any) => {
  if (req.headers['x-consent'] === 'no') { res.sendStatus(403); return }
  next()
} }))
import { aiSelection, aiSelectionMiddleware } from './aiSelection'
import { usageContext } from './usageLog'
import { activeChatModel, chatCompletion, chatModelChain, embed, listAiModels, resolveProviders, resolveVoiceProvider, transcribeAudio } from './aiClient'
import { voiceTurnRouter } from '../routes/voiceTurn'
import { aiSettingsRouter } from '../routes/aiSettings'
import { aiCors } from '../middleware/aiCors'
import { config } from '../config'

const realFetch = globalThis.fetch
const servers: Server[] = []
async function serve(app: express.Express): Promise<string> {
  const server = createServer(app)
  servers.push(server)
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`
}
afterEach(async () => {
  vi.unstubAllGlobals()
  await Promise.all(servers.splice(0).map(server => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()) })))
})
const ok = () => new Response(JSON.stringify({ choices: [{ message: { content: 'ok' } }] }))

describe('request provider contract', () => {
  beforeEach(() => { vi.stubGlobal('fetch', vi.fn(async () => ok())) })
  it('keeps defaults and Morpheus model fallback chain with no selection', async () => {
    expect(chatModelChain()).toEqual(['managed-model', 'fallback-a', 'fallback-b'])
    await chatCompletion([], { model: 'route-model' })
    const [url, init] = vi.mocked(fetch).mock.calls[0]
    expect(url).toBe('https://api.mor.org/api/v1/chat/completions')
    expect(JSON.parse(String(init?.body)).model).toBe('route-model')
  })
  it.each(['venice', 'morpheus', 'together'] as const)('uses matching managed key for %s', async provider => {
    await aiSelection.run({ provider }, async () => {
      const p = resolveProviders().primary
      expect(p.name).toBe(provider)
      expect(p.apiKey).toBe({ venice: 'managed-v', morpheus: 'managed-m', together: 'managed-t' }[provider])
      await chatCompletion([])
    })
  })
  it('model-only request overrides explicit route defaults and opts.provider; disables fallbacks', async () => {
    await aiSelection.run({ model: 'user-model' }, async () => {
      expect(activeChatModel()).toBe('user-model')
      expect(chatModelChain()).toEqual(['user-model'])
      await chatCompletion([], { model: 'old-route-model', provider: { ...resolveProviders().primary, name: 'venice' } })
    })
    const [url, init] = vi.mocked(fetch).mock.calls[0]
    expect(String(url)).toContain('api.mor.org')
    expect(JSON.parse(String(init?.body)).model).toBe('user-model')
    expect(chatModelChain()).toHaveLength(3)
  })
  it('explicit failures stay on selected provider/model and redact upstream errors', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => new Response('private-key-and-upstream-body', { status: 503 })))
    await aiSelection.run({ provider: 'openai', key: 'byok', model: 'user-model' }, async () => {
      const response = await chatCompletion([], { retry: { attempts: 2, sleep: async () => {} } })
      expect(response.status).toBe(503)
      expect(await response.text()).not.toContain('private-key')
    })
    expect(fetch).toHaveBeenCalledTimes(2)
    for (const [url, init] of vi.mocked(fetch).mock.calls) {
      expect(url).toBe('https://api.openai.com/v1/chat/completions')
      expect(JSON.parse(String(init?.body)).model).toBe('user-model')
      expect(init?.redirect).toBe('manual')
    }
  })
  it('rejects missing provider credentials or model without falling back', async () => {
    await aiSelection.run({ provider: 'openai' }, async () => expect(chatCompletion([])).rejects.toThrow('API key'))
    await aiSelection.run({ provider: 'openai', key: 'k' }, async () => expect(chatCompletion([])).rejects.toThrow('requires a model'))
    expect(fetch).not.toHaveBeenCalled()
  })
  it('embeddings, STT, and voice resolver retain defaults inside selection', async () => {
    vi.stubGlobal('fetch', vi.fn(async (url: string) => new Response(JSON.stringify(
      url.endsWith('/embeddings') ? { data: [{ index: 0, embedding: [1, 2] }] } : { text: 'words' },
    ))))
    await aiSelection.run({ provider: 'openai', key: 'user-key', model: 'user-model' }, async () => {
      expect(await embed(['test'])).toEqual([[1, 2]])
      expect(await transcribeAudio(Buffer.from('a'), 'a.wav')).toBe('words')
      expect(resolveVoiceProvider().name).toBe('together')
    })
    expect(vi.mocked(fetch).mock.calls[0][0]).toBe('https://api.mor.org/api/v1/embeddings')
    expect(vi.mocked(fetch).mock.calls[1][0]).toBe('https://api.together.xyz/v1/audio/transcriptions')
    expect(JSON.stringify(vi.mocked(fetch).mock.calls)).not.toContain('user-key')
  })
  it('records selected non-streaming responses without changing the response', async () => {
    const log = vi.spyOn(console, 'log').mockImplementation(() => {})
    vi.stubGlobal('fetch', vi.fn(async () => new Response(JSON.stringify({ model: 'selected-model', usage: { prompt_tokens: 5, completion_tokens: 2 }, cost: { usd: 0.01 }, choices: [] }))))
    await aiSelection.run({ provider: 'venice', model: 'selected-model' }, () => usageContext.run({ uid: 'user', route: '/v1/ai/entry-ai' }, async () => {
      const response = await chatCompletion([])
      expect((await response.json() as any).model).toBe('selected-model')
    }))
    expect(JSON.parse(String(log.mock.calls[0][0]))).toMatchObject({ uid: 'user', model: 'selected-model', costUsd: 0.01 })
    log.mockRestore()
  })

  it('disables Venice web search/scraping and passes optional discovery metadata', async () => {
    await aiSelection.run({ provider: 'venice' }, () => chatCompletion([]))
    expect(JSON.parse(String(vi.mocked(fetch).mock.calls[0][1]?.body)).venice_parameters).toEqual({ enable_web_search: 'off', enable_web_scraping: false })
    vi.stubGlobal('fetch', vi.fn(async () => new Response(JSON.stringify({ data: [
      { id: 'private-model', model_spec: { privacy: 'private', availableContextTokens: 1000, capabilities: { supportsE2EE: true, supportsTeeAttestation: false } } },
      { id: 'unknown' }, { id: 3 },
    ] }))))
    const result = await aiSelection.run({ provider: 'venice' }, listAiModels)
    expect(result).toEqual({ provider: 'venice', models: [
      { id: 'private-model', privacy: 'private', availableContextTokens: 1000, capabilities: { e2ee: true, tee: false } },
      { id: 'unknown' },
    ] })
  })
  it('sanitizes thrown transport and malformed upstream JSON errors', async () => {
    await aiSelection.run({ provider: 'openai', key: 'k', model: 'm' }, async () => {
      vi.stubGlobal('fetch', vi.fn(async () => { throw new Error('key-secret') }))
      await expect(chatCompletion([], { retry: { attempts: 1 } })).rejects.toThrow('Selected AI provider request failed')
      vi.stubGlobal('fetch', vi.fn(async () => new Response('key-secret malformed')))
      const response = await chatCompletion([])
      await expect(response.json()).rejects.toThrow('Invalid selected AI provider response')
    })
  })
})

describe('mounted settings routes and streaming isolation', () => {
  it('uses the managed Venice default for an older model-only client, including selected voice', async () => {
    const previousProvider = config.AI_PROVIDER
    const previousModel = (config as any).VENICE_CHAT_MODEL
    config.AI_PROVIDER = 'venice'
    ;(config as any).VENICE_CHAT_MODEL = 'deepseek-v4-1-flash-uncensored'
    try {
      const upstream = vi.fn(async (_url: string, _init: RequestInit) => new Response('data: [DONE]\n\n'))
      vi.stubGlobal('fetch', upstream)
      const app = express().use(express.json()).use('/v1/ai', aiSettingsRouter).use('/v1/ai/voice-turn', voiceTurnRouter)
      const base = await serve(app)
      const response = await realFetch(`${base}/v1/ai/voice-turn/selected`, {
        method: 'POST',
        headers: { Authorization: 'Bearer user', 'Content-Type': 'application/json', 'X-Argo-AI-Model': 'abliteration-abliterated-model-large-flash' },
        body: JSON.stringify({ chatId: 'chat', isOpening: true, useConversationModel: true }),
      })
      expect(response.status).toBe(200)
      expect(JSON.parse(String(upstream.mock.calls[0][1].body)).model).toBe('deepseek-v4-1-flash-uncensored')
    } finally {
      config.AI_PROVIDER = previousProvider
      ;(config as any).VENICE_CHAT_MODEL = previousModel
    }
  })
  it('requires authentication and consent before model discovery, without requiring a model', async () => {
    const upstream = vi.fn(async () => new Response(JSON.stringify({ data: [{ id: 'one' }] })))
    vi.stubGlobal('fetch', upstream)
    const app = express().use('/v1/ai', aiCors, aiSettingsRouter)
    const base = await serve(app)
    const headers = { 'X-Argo-AI-Provider': 'openai', 'X-Argo-AI-Key': 'user-key' }
    expect((await realFetch(`${base}/v1/ai/models`, { headers })).status).toBe(401)
    expect((await realFetch(`${base}/v1/ai/models`, { headers: { ...headers, Authorization: 'Bearer user', 'x-consent': 'no' } })).status).toBe(403)
    expect(upstream).not.toHaveBeenCalled()
    const response = await realFetch(`${base}/v1/ai/models`, { headers: { ...headers, Authorization: 'Bearer user' } })
    expect(await response.json()).toEqual({ models: [{ id: 'one' }], provider: 'openai' })
    expect(response.headers.get('cache-control')).toBe('no-store')
    expect(response.headers.get('x-argo-ai-scope')).toContain('embeddings=server-default')
    expect(config.AI_PROVIDER).toBe('morpheus')
  })
  it('accepts browser preflight for every selection header', async () => {
    const base = await serve(express().use('/v1/ai', aiCors, aiSettingsRouter))
    const response = await realFetch(`${base}/v1/ai/models`, { method: 'OPTIONS' })
    expect(response.status).toBe(204)
    for (const name of ['Provider', 'Model', 'Key', 'Base-URL']) expect(response.headers.get('access-control-allow-headers')).toContain(`X-Argo-AI-${name}`)
  })
  it('uses the managed text model on current calls and preserves the legacy call default', async () => {
    const upstream = vi.fn(async (_url: string, _init: RequestInit) => new Response('data: [DONE]\n\n'))
    vi.stubGlobal('fetch', upstream)
    const app = express().use(express.json()).use('/v1/ai', aiSettingsRouter).use('/v1/ai/voice-turn', voiceTurnRouter)
    const base = await serve(app)
    for (const flags of [{ useConversationModel: true }, {}]) {
      const response = await realFetch(`${base}/v1/ai/voice-turn`, {
        method: 'POST', headers: { Authorization: 'Bearer user', 'Content-Type': 'application/json' },
        body: JSON.stringify({ chatId: 'chat', isOpening: true, includePromptDetails: true, ...flags }),
      })
      expect(response.ok).toBe(true)
      const model = flags.useConversationModel ? activeChatModel() : resolveVoiceProvider().chatModel
      expect(await response.text()).toContain(`"textModelID":"${model}"`)
    }
    expect(upstream.mock.calls.map(([url, init]) => [url, JSON.parse(String(init.body)).model])).toEqual([
      ['https://api.mor.org/api/v1/chat/completions', 'managed-model'],
      ['https://api.together.xyz/v1/chat/completions', resolveVoiceProvider().chatModel],
    ])
  })

  it('routes the opening and follow-up to the selected Venice model and reports it', async () => {
    const upstream = vi.fn(async (_url: string, _init: RequestInit) => new Response(
      'data: {"choices":[{"delta":{"content":"ok"}}]}\n\ndata: [DONE]\n\n',
    ))
    vi.stubGlobal('fetch', upstream)
    const app = express().use(express.json()).use('/v1/ai', aiSettingsRouter).use('/v1/ai/voice-turn', voiceTurnRouter)
    const base = await serve(app)
    const headers = { Authorization: 'Bearer user', 'Content-Type': 'application/json',
      'X-Argo-AI-Provider': 'venice', 'X-Argo-AI-Key': 'personal-key', 'X-Argo-AI-Model': 'selected-model' }
    for (const turn of [{ isOpening: true }, { message: 'Follow-up', history: [{ role: 'assistant', content: 'Opening?' }] }]) {
      const response = await realFetch(`${base}/v1/ai/voice-turn/selected`, {
        method: 'POST', headers, body: JSON.stringify({ chatId: 'chat', includePromptDetails: true, useConversationModel: true, ...turn }),
      })
      expect(response.status).toBe(200)
      expect(await response.text()).toContain('"textModelID":"selected-model"')
    }
    expect(upstream).toHaveBeenCalledTimes(2)
    for (const [url, init] of upstream.mock.calls) {
      expect(url).toBe('https://api.venice.ai/api/v1/chat/completions')
      expect(JSON.parse(String(init.body)).model).toBe('selected-model')
      expect(init.headers).toMatchObject({ Authorization: 'Bearer personal-key' })
    }
    const noSelection = await realFetch(`${base}/v1/ai/voice-turn/selected`, {
      method: 'POST', headers: { Authorization: 'Bearer user', 'Content-Type': 'application/json' },
      body: JSON.stringify({ chatId: 'chat', isOpening: true }),
    })
    expect(noSelection.status).toBe(400)
    expect(upstream).toHaveBeenCalledTimes(2)
  })
  it.each([
    { 'X-Argo-AI-Provider': 'invalid' },
    { 'X-Argo-AI-Provider': 'openai' },
    { 'X-Argo-AI-Provider': 'custom', 'X-Argo-AI-Key': 'key', 'X-Argo-AI-Base-URL': 'http://public.example' },
    { 'X-Argo-AI-Provider': 'custom', 'X-Argo-AI-Key': 'key', 'X-Argo-AI-Base-URL': 'https://user:pass@public.example' },
    { 'X-Argo-AI-Base-URL': 'https://public.example' },
  ])('rejects invalid selection before external calls: %j', async headers => {
    const upstream = vi.fn(); vi.stubGlobal('fetch', upstream)
    const app = express().use(aiSelectionMiddleware).get('/', (_req, res) => res.sendStatus(200))
    const base = await serve(app)
    expect((await realFetch(base, { headers: headers as Record<string, string> })).status).toBe(400)
    expect(upstream).not.toHaveBeenCalled()
  })
  it('isolates overlapping users and defaults across awaits and streaming reads', async () => {
    const upstream = vi.fn(async (_url: unknown, init: RequestInit) => {
      const model = JSON.parse(String(init.body)).model
      const key = (init.headers as Record<string, string>).Authorization
      await new Promise(resolve => setTimeout(resolve, model === 'a' ? 15 : 3))
      return new Response(new ReadableStream({ async start(controller) {
        await new Promise(resolve => setTimeout(resolve, 8))
        controller.enqueue(new TextEncoder().encode(`${model}:${key}`)); controller.close()
      } }))
    })
    vi.stubGlobal('fetch', upstream)
    const app = express().use('/v1/ai', aiSettingsRouter)
    app.get('/v1/ai/chat', async (_req, res) => {
      const response = await chatCompletion([], { stream: true })
      const output = await response.text()
      res.write(`${output}|${activeChatModel()}`)
      await new Promise(resolve => setTimeout(resolve, 5))
      res.end(`|${activeChatModel()}`)
    })
    const base = await serve(app)
    const outputs = await Promise.all(['a', 'b', null].map(async model => {
      const headers: Record<string, string> = model ? { 'X-Argo-AI-Provider': 'openai', 'X-Argo-AI-Model': model, 'X-Argo-AI-Key': `key-${model}` } : {}
      return (await realFetch(`${base}/v1/ai/chat`, { headers })).text()
    }))
    expect(outputs).toEqual(['a:Bearer key-a|a|a', 'b:Bearer key-b|b|b', 'managed-model:Bearer managed-m|managed-model|managed-model'])
    expect(aiSelection.getStore()).toBeUndefined()
  })
})

beforeEach(async () => {
  const store = await vaultStoreWith('user', [{ itemId: 'chat' }])
  _setVaultCatalogForTests(() => store)
})
afterEach(() => _setVaultCatalogForTests())
