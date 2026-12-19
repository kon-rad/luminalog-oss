import { vi, describe, it, expect, beforeEach, afterEach } from 'vitest'

// Mock config so importing aiClient doesn't trigger env validation / process.exit.
// The `config` object is mutable so provider-switch tests can toggle AI_PROVIDER etc.
vi.mock('../config', () => {
  const config: any = {
    TOGETHER_AI_API_KEY: 'k',
    TOGETHER_EMBEDDING_MODEL: 'togethercomputer/m2-bert-80M-8k-retrieval',
    TOGETHER_WHISPER_MODEL: 'whisper',
  }
  return { config }
})

import { config } from '../config'
import {
  fetchWithRetry,
  chatCompletion,
  chatModelChain,
  resolveProviders,
  transcribeAudio,
  embed,
} from './aiClient'

const noSleep = async () => {}

// Minimal Response-shaped stub. `body.cancel` lets fetchWithRetry drain a
// discarded transient response without a real ReadableStream.
function resp(status: number) {
  return {
    status,
    ok: status >= 200 && status < 300,
    body: { cancel: vi.fn(async () => {}) },
  } as any
}

describe('fetchWithRetry', () => {
  beforeEach(() => { vi.unstubAllGlobals() })

  it('retries a transient 503 then returns the eventual 200', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(resp(503))
      .mockResolvedValueOnce(resp(200))
    vi.stubGlobal('fetch', fetchMock)

    const res = await fetchWithRetry('https://x', { method: 'POST' }, { sleep: noSleep })

    expect(res.status).toBe(200)
    expect(fetchMock).toHaveBeenCalledTimes(2)
  })

  it('does NOT retry a non-transient 400', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(resp(400))
    vi.stubGlobal('fetch', fetchMock)

    const res = await fetchWithRetry('https://x', {}, { sleep: noSleep })

    expect(res.status).toBe(400)
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })

  it('retries a thrown network error then succeeds', async () => {
    const fetchMock = vi
      .fn()
      .mockRejectedValueOnce(new Error('ECONNRESET'))
      .mockResolvedValueOnce(resp(200))
    vi.stubGlobal('fetch', fetchMock)

    const res = await fetchWithRetry('https://x', {}, { sleep: noSleep })

    expect(res.status).toBe(200)
    expect(fetchMock).toHaveBeenCalledTimes(2)
  })

  it('gives up after maxAttempts and returns the last transient response', async () => {
    const fetchMock = vi.fn().mockResolvedValue(resp(503))
    vi.stubGlobal('fetch', fetchMock)

    const res = await fetchWithRetry('https://x', {}, { sleep: noSleep, attempts: 3 })

    expect(res.status).toBe(503)
    expect(fetchMock).toHaveBeenCalledTimes(3)
  })

  it('passes an AbortSignal so a hung request can time out', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(resp(200))
    vi.stubGlobal('fetch', fetchMock)

    await fetchWithRetry('https://x', {}, { sleep: noSleep })

    expect(fetchMock.mock.calls[0][1].signal).toBeInstanceOf(AbortSignal)
  })
})

describe('transcribeAudio', () => {
  beforeEach(() => { vi.unstubAllGlobals() })

  function jsonResp(payload: any) {
    return { status: 200, ok: true, json: async () => payload, text: async () => '' } as any
  }

  // Regression: Together's default `json` format returns only one chunk's text
  // for paused/chunked audio, truncating multi-minute voice memos to ~40-80
  // words. We must request `verbose_json` to get the full transcript.
  it('requests verbose_json (with model before file) so paused audio is not truncated', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResp({ text: 'full transcript', segments: [] }))
    vi.stubGlobal('fetch', fetchMock)

    const out = await transcribeAudio(Buffer.from('audio'), 'clip.m4a')

    expect(out).toBe('full transcript')
    const body = fetchMock.mock.calls[0][1].body as FormData
    expect(body.get('response_format')).toBe('verbose_json')
    expect(body.get('model')).toBe('whisper')
    expect(body.get('prompt')).toContain('natural paragraph breaks')
    expect(body.get('prompt')).toContain('do not summarize, omit, or invent content')
  })

  it('falls back to concatenating segments when top-level text is missing', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResp({
      segments: [{ text: 'part one ' }, { text: ' part two' }],
    }))
    vi.stubGlobal('fetch', fetchMock)

    const out = await transcribeAudio(Buffer.from('a'), 'c.m4a')

    expect(out).toBe('part one part two')
  })

  // Reliability: Together's serverless Whisper intermittently 429/500s under load.
  // The call must retry transiently (a fresh FormData per attempt — the body is
  // single-use once streamed) instead of surfacing a one-off blip as a failure.
  it('retries a transient 429 then succeeds, rebuilding the multipart body each attempt', async () => {
    const transient = { status: 429, ok: false, body: { cancel: vi.fn(async () => {}) }, text: async () => 'busy' } as any
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(transient)
      .mockResolvedValueOnce(jsonResp({ text: 'full transcript', segments: [] }))
    vi.stubGlobal('fetch', fetchMock)

    const out = await transcribeAudio(Buffer.from('audio'), 'clip.m4a', { sleep: noSleep })

    expect(out).toBe('full transcript')
    expect(fetchMock).toHaveBeenCalledTimes(2)
    // Each attempt gets its own valid FormData (not a reused, already-consumed one).
    for (const call of fetchMock.mock.calls) {
      const body = call[1].body as FormData
      expect(body.get('model')).toBe('whisper')
      expect(body.get('response_format')).toBe('verbose_json')
    }
  })
})

describe('transcribeAudio (provider routing, ADR-0138)', () => {
  beforeEach(() => { vi.unstubAllGlobals() })
  afterEach(() => {
    delete (config as any).AI_PROVIDER
    delete (config as any).VENICE_AI_API_KEY
    delete (config as any).VENICE_BASE_URL
    delete (config as any).VENICE_STT_MODEL
  })

  function jsonResp(payload: any) {
    return { status: 200, ok: true, json: async () => payload, text: async () => '' } as any
  }

  it('routes to Venice with openai/whisper-large-v3 when AI_PROVIDER=venice', async () => {
    ;(config as any).AI_PROVIDER = 'venice'
    ;(config as any).VENICE_AI_API_KEY = 'vk'
    ;(config as any).VENICE_STT_MODEL = 'openai/whisper-large-v3'
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResp({ text: 'venice transcript' }))
    vi.stubGlobal('fetch', fetchMock)

    const out = await transcribeAudio(Buffer.from('audio'), 'clip.m4a')

    expect(out).toBe('venice transcript')
    const [url, init] = fetchMock.mock.calls[0]
    expect(String(url)).toContain('venice.ai')
    expect(String(url)).toContain('/audio/transcriptions')
    const body = init.body as FormData
    expect(body.get('model')).toBe('openai/whisper-large-v3')
    expect(body.get('response_format')).toBe('json')
    expect(body.get('prompt')).toContain('natural paragraph breaks')
    expect(init.headers.Authorization).toBe('Bearer vk')
  })

  it('still routes to Together when AI_PROVIDER=morpheus (Morpheus has no STT)', async () => {
    ;(config as any).AI_PROVIDER = 'morpheus'
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResp({ text: 'together transcript', segments: [] }))
    vi.stubGlobal('fetch', fetchMock)

    const out = await transcribeAudio(Buffer.from('audio'), 'clip.m4a')

    expect(out).toBe('together transcript')
    expect(String(fetchMock.mock.calls[0][0])).toContain('together.xyz')
  })

  it('throws when Venice is active with no API key configured', async () => {
    ;(config as any).AI_PROVIDER = 'venice' // no VENICE_AI_API_KEY
    await expect(transcribeAudio(Buffer.from('a'), 'c.m4a')).rejects.toThrow(/no API key/)
  })
})

describe('chatCompletion transient resilience', () => {
  beforeEach(() => { vi.unstubAllGlobals() })

  it('survives a 503-then-200 from Together and returns the ok response', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(resp(503))
      .mockResolvedValueOnce(resp(200))
    vi.stubGlobal('fetch', fetchMock)

    const res = await chatCompletion([{ role: 'user', content: 'hi' }], { stream: true })

    expect(res.ok).toBe(true)
    expect(fetchMock).toHaveBeenCalledTimes(2)
  })
})

describe('chatCompletion veniceModel option', () => {
  beforeEach(() => { vi.unstubAllGlobals() })
  afterEach(() => { vi.unstubAllGlobals(); (config as any).AI_PROVIDER = undefined; (config as any).VENICE_AI_API_KEY = undefined })

  it('uses the requested model on managed Venice', async () => {
    ;(config as any).AI_PROVIDER = 'venice'
    ;(config as any).VENICE_AI_API_KEY = 'vk'
    const fetchMock = vi.fn().mockResolvedValue(resp(200))
    vi.stubGlobal('fetch', fetchMock)
    await chatCompletion([{ role: 'user', content: 'hi' }], { veniceModel: 'deepseek-v4-1-flash-uncensored' })
    expect(JSON.parse(fetchMock.mock.calls[0][1].body).model).toBe('deepseek-v4-1-flash-uncensored')
  })

  it('ignores it on other providers', async () => {
    ;(config as any).AI_PROVIDER = 'morpheus'
    ;(config as any).MORPHEUS_API_KEY = 'mk'
    const fetchMock = vi.fn().mockResolvedValue(resp(200))
    vi.stubGlobal('fetch', fetchMock)
    await chatCompletion([{ role: 'user', content: 'hi' }], { veniceModel: 'deepseek-v4-1-flash-uncensored' })
    expect(JSON.parse(fetchMock.mock.calls[0][1].body).model).not.toBe('deepseek-v4-1-flash-uncensored')
    ;(config as any).MORPHEUS_API_KEY = undefined
  })
})

// --- Provider switch (ADR-0085/0087) — single active provider, NO fallback --------
// These mutate the shared mocked `config`; reset the switch fields after each.
function resetProviderConfig() {
  const c = config as any
  c.AI_PROVIDER = undefined
  c.MORPHEUS_API_KEY = undefined
  c.MORPHEUS_BASE_URL = undefined
  c.MORPHEUS_CHAT_MODEL = undefined
  c.MORPHEUS_CHAT_MODEL_FALLBACKS = undefined
  c.VENICE_AI_API_KEY = undefined
  c.VENICE_BASE_URL = undefined
  c.VENICE_CHAT_MODEL = undefined
  c.VENICE_EMBEDDING_MODEL = undefined
}

// ── Morpheus model fallback chain (resilience) ───────────────────────────────
// Morpheus per-model priority-gating means the primary slug can 503 while another
// routable slug still serves. `chatModelChain()` is the ordered, de-duped list the
// entry-AI generator walks (primary first, then fallbacks) — all Morpheus slugs, so
// journal content never leaves the private gateway.
describe('chatModelChain', () => {
  beforeEach(resetProviderConfig)
  afterEach(resetProviderConfig)

  it('returns only the single model for the together provider (no fallback)', () => {
    // AI_PROVIDER unset → together. No fallback chain regardless of the Morpheus var.
    ;(config as any).MORPHEUS_CHAT_MODEL_FALLBACKS = 'glm-5.2'
    const chain = chatModelChain()
    expect(chain).toEqual([resolveProviders().primary.chatModel])
    expect(chain).toHaveLength(1)
  })

  it('prepends the primary Morpheus slug then the parsed fallbacks', () => {
    config.AI_PROVIDER = 'morpheus'
    config.MORPHEUS_CHAT_MODEL = 'deepseek-v4-flash'
    ;(config as any).MORPHEUS_CHAT_MODEL_FALLBACKS = 'glm-5.2, gemini-3.1-pro-preview'
    expect(chatModelChain()).toEqual([
      'deepseek-v4-flash',
      'glm-5.2',
      'gemini-3.1-pro-preview',
    ])
  })

  it('trims, drops blanks, and de-dupes (incl. a fallback equal to the primary)', () => {
    config.AI_PROVIDER = 'morpheus'
    config.MORPHEUS_CHAT_MODEL = 'p'
    ;(config as any).MORPHEUS_CHAT_MODEL_FALLBACKS = ' a , b ,a, , p '
    expect(chatModelChain()).toEqual(['p', 'a', 'b'])
  })

  it('is just the primary when there are no fallbacks configured', () => {
    config.AI_PROVIDER = 'morpheus'
    config.MORPHEUS_CHAT_MODEL = 'deepseek-v4-flash'
    ;(config as any).MORPHEUS_CHAT_MODEL_FALLBACKS = ''
    expect(chatModelChain()).toEqual(['deepseek-v4-flash'])
  })
})

describe('resolveProviders', () => {
  beforeEach(resetProviderConfig)
  afterEach(resetProviderConfig)

  it('resolves Together when AI_PROVIDER is unset', () => {
    const { primary } = resolveProviders()
    expect(primary.name).toBe('together')
    expect(primary.baseUrl).toContain('together.xyz')
  })

  it('resolves Morpheus as the active provider when AI_PROVIDER=morpheus', () => {
    config.AI_PROVIDER = 'morpheus'
    config.MORPHEUS_API_KEY = 'mk'
    config.MORPHEUS_CHAT_MODEL = 'claude-opus-4.8'
    const { primary } = resolveProviders()
    expect(primary.name).toBe('morpheus')
    expect(primary.apiKey).toBe('mk')
    expect(primary.chatModel).toBe('claude-opus-4.8')
  })

  it('defaults Venice chat to DeepSeek V4.1 Flash Uncensored', () => {
    config.AI_PROVIDER = 'venice'
    expect(resolveProviders().primary.chatModel).toBe('deepseek-v4-1-flash-uncensored')
  })

  it.each(['gemini-4-neon', 'gemini-3-5-flash-lite'])('maps the Venice model %s to Flash', async model => {
    config.AI_PROVIDER = 'venice'
    ;(config as any).VENICE_CHAT_MODEL = model
    expect(resolveProviders().primary.chatModel).toBe('gemini-3-5-flash')
  })

  it('resolves Venice as the active provider when AI_PROVIDER=venice', () => {
    config.AI_PROVIDER = 'venice'
    ;(config as any).VENICE_AI_API_KEY = 'vk'
    ;(config as any).VENICE_CHAT_MODEL = 'gemini-3-5-flash-lite'
    const { primary } = resolveProviders()
    expect(primary.name).toBe('venice')
    expect(primary.apiKey).toBe('vk')
    expect(primary.chatModel).toBe('gemini-3-5-flash')
    expect(primary.baseUrl).toContain('venice.ai')
    // ADR-0139: Venice embeds with BGE-M3 by default, the same model Morpheus
    // uses, so the provider switch keeps the production Chroma index compatible.
    expect(primary.embeddingModel).toBe('text-embedding-bge-m3')
  })
})

describe('chatCompletion (single provider, no fallback)', () => {
  beforeEach(() => { vi.unstubAllGlobals(); resetProviderConfig() })
  afterEach(resetProviderConfig)

  it('hits the active provider (Morpheus) and returns its response', async () => {
    config.AI_PROVIDER = 'morpheus'
    config.MORPHEUS_API_KEY = 'mk'
    const fetchMock = vi.fn().mockResolvedValueOnce(resp(200))
    vi.stubGlobal('fetch', fetchMock)

    const res = await chatCompletion([{ role: 'user', content: 'hi' }])

    expect(res.ok).toBe(true)
    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(fetchMock.mock.calls[0][0]).toContain('mor.org')
  })

  it('does NOT fall back to Together on a non-ok Morpheus response', async () => {
    config.AI_PROVIDER = 'morpheus'
    config.MORPHEUS_API_KEY = 'mk'
    // Morpheus exhausts its retries with 500s; the 500 is returned as-is — Together is never called.
    const fetchMock = vi.fn().mockResolvedValue(resp(500))
    vi.stubGlobal('fetch', fetchMock)

    const res = await chatCompletion([{ role: 'user', content: 'hi' }])

    expect(res.status).toBe(500)
    for (const call of fetchMock.mock.calls) {
      expect(call[0]).toContain('mor.org')
      expect(call[0]).not.toContain('together.xyz')
    }
  })

  it('throws when the active provider has no API key', async () => {
    config.AI_PROVIDER = 'morpheus' // no MORPHEUS_API_KEY
    await expect(chatCompletion([{ role: 'user', content: 'hi' }])).rejects.toThrow(/no API key/)
  })

  it('hits the active provider (Venice) and returns its response', async () => {
    config.AI_PROVIDER = 'venice'
    ;(config as any).VENICE_AI_API_KEY = 'vk'
    const fetchMock = vi.fn().mockResolvedValueOnce(resp(200))
    vi.stubGlobal('fetch', fetchMock)

    const res = await chatCompletion([{ role: 'user', content: 'hi' }])

    expect(res.ok).toBe(true)
    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(fetchMock.mock.calls[0][0]).toContain('venice.ai')
  })

  it('throws when Venice is active with no API key configured', async () => {
    config.AI_PROVIDER = 'venice' // no VENICE_AI_API_KEY
    await expect(chatCompletion([{ role: 'user', content: 'hi' }])).rejects.toThrow(/no API key/)
  })
})

// ── embeddings via the active provider (ADR-0139) ─────────────────────────────
// embed() is LIVE (ragStore RAG index/search, cognitiveMap dedupe). Venice embeds
// with BGE-M3 by default so the provider switch keeps the Chroma index compatible.
describe('embed (active provider)', () => {
  beforeEach(() => { vi.unstubAllGlobals(); resetProviderConfig() })
  afterEach(() => { vi.unstubAllGlobals(); resetProviderConfig() })

  function embedResp(payload: { data: Array<{ embedding: number[]; index: number }> }) {
    return { status: 200, ok: true, json: async () => payload, text: async () => '' } as any
  }

  it('POSTs model text-embedding-bge-m3 to the Venice embeddings endpoint', async () => {
    config.AI_PROVIDER = 'venice'
    ;(config as any).VENICE_AI_API_KEY = 'vk'
    const fetchMock = vi.fn().mockResolvedValueOnce(embedResp({
      data: [{ embedding: [0.1, 0.2], index: 0 }],
    }))
    vi.stubGlobal('fetch', fetchMock)

    const out = await embed(['a passage'])

    expect(out).toEqual([[0.1, 0.2]])
    const [url, init] = fetchMock.mock.calls[0]
    expect(String(url)).toContain('venice.ai')
    expect(String(url)).toContain('/embeddings')
    expect(init.headers.Authorization).toBe('Bearer vk')
    const body = JSON.parse(init.body as string)
    expect(body.model).toBe('text-embedding-bge-m3')
    expect(body.input).toEqual(['a passage'])
  })

  it('restores sorted order from a shuffled response', async () => {
    config.AI_PROVIDER = 'venice'
    ;(config as any).VENICE_AI_API_KEY = 'vk'
    const fetchMock = vi.fn().mockResolvedValueOnce(embedResp({
      data: [{ embedding: [2], index: 1 }, { embedding: [1], index: 0 }],
    }))
    vi.stubGlobal('fetch', fetchMock)

    const out = await embed(['first', 'second'])
    expect(out).toEqual([[1], [2]])
  })

  it('throws a clear config error if no embedding model is set, not an opaque 400', async () => {
    config.AI_PROVIDER = 'venice'
    ;(config as any).VENICE_AI_API_KEY = 'vk'
    ;(config as any).VENICE_EMBEDDING_MODEL = '' // overrides the default to nothing

    await expect(embed(['x'])).rejects.toThrow(/no embedding model configured/)
  })
})

// ── voice provider routing (ADR-0109) ────────────────────────────────────────

import { resolveVoiceProvider } from './aiClient'

describe('resolveVoiceProvider', () => {
  afterEach(() => {
    delete (config as any).VOICE_AI_PROVIDER
    delete (config as any).VOICE_CHAT_MODEL
    delete (config as any).AI_PROVIDER
  })

  it('defaults to Together with the fast voice model, even when the global provider is Morpheus', () => {
    // The whole point of the split: summaries/text chat stay on Morpheus while the
    // latency-critical voice turn runs somewhere that can actually serve it.
    ;(config as any).AI_PROVIDER = 'morpheus'
    const p = resolveVoiceProvider()
    expect(p.name).toBe('together')
    expect(p.chatModel).toBe('meta-llama/Llama-3.3-70B-Instruct-Turbo')
  })

  it('switches to Morpheus by env alone, with a routable non-reasoning default slug', () => {
    ;(config as any).VOICE_AI_PROVIDER = 'morpheus'
    const p = resolveVoiceProvider()
    expect(p.name).toBe('morpheus')
    // NOT deepseek-v4-pro: it is a reasoning model whose text lands in
    // `reasoning_content`, so it would stream an empty reply to the call.
    expect(p.chatModel).toBe('deepseek-v4-flash')
    expect(p.chatModel).not.toBe('deepseek-v4-pro')
  })

  it('lets VOICE_CHAT_MODEL override the chosen provider default', () => {
    ;(config as any).VOICE_AI_PROVIDER = 'morpheus'
    ;(config as any).VOICE_CHAT_MODEL = 'some-better-slug'
    expect(resolveVoiceProvider().chatModel).toBe('some-better-slug')
  })

  it('switches to Venice by env, with the Venice voice default model', () => {
    ;(config as any).VOICE_AI_PROVIDER = 'venice'
    const p = resolveVoiceProvider()
    expect(p.name).toBe('venice')
    expect(p.chatModel).toBe('deepseek-v4-1-flash-uncensored')
  })

  it('lets VOICE_CHAT_MODEL override the Venice default too', () => {
    ;(config as any).VOICE_AI_PROVIDER = 'venice'
    ;(config as any).VOICE_CHAT_MODEL = 'some-other-venice-slug'
    expect(resolveVoiceProvider().chatModel).toBe('some-other-venice-slug')
  })

  it('does not disturb the global provider resolution', () => {
    ;(config as any).AI_PROVIDER = 'morpheus'
    ;(config as any).VOICE_AI_PROVIDER = 'together'
    resolveVoiceProvider()
    expect(resolveProviders().primary.name).toBe('morpheus')
  })
})

describe('chatCompletion provider + retry overrides', () => {
  afterEach(() => { vi.unstubAllGlobals(); delete (config as any).AI_PROVIDER })

  it('uses the passed provider and forwards the retry budget', async () => {
    const fetchMock = vi.fn(async (_url: string, _init: any) => resp(200))
    vi.stubGlobal('fetch', fetchMock)
    await chatCompletion([{ role: 'user', content: 'hi' }], {
      provider: { name: 'together', baseUrl: 'https://example.test/v1', apiKey: 'kk', chatModel: 'm', embeddingModel: 'e' },
      retry: { attempts: 2, timeoutMs: 6_000, sleep: noSleep },
    })
    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(fetchMock.mock.calls[0][0]).toBe('https://example.test/v1/chat/completions')
    expect(JSON.parse((fetchMock.mock.calls[0][1] as any).body).model).toBe('m')
  })

  it('stops after the voice attempt budget instead of the default 3', async () => {
    const fetchMock = vi.fn(async () => resp(503))
    vi.stubGlobal('fetch', fetchMock)
    const res = await chatCompletion([{ role: 'user', content: 'hi' }], {
      provider: { name: 'together', baseUrl: 'https://example.test/v1', apiKey: 'kk', chatModel: 'm', embeddingModel: 'e' },
      retry: { attempts: 2, timeoutMs: 6_000, sleep: noSleep },
    })
    // 2 attempts, not 3 — a voice turn cannot afford the background budget.
    expect(fetchMock).toHaveBeenCalledTimes(2)
    expect(res.status).toBe(503)
  })
})
