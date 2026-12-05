// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { aiRequestHeaders, getAISettings, hasAIKey, removeAIKey, saveAIKey, saveAISettings, setAIAccount } from './settings'
const identity = vi.hoisted(() => ({ uid: 'alice', getIdToken: vi.fn(async () => 'token') }))
vi.mock('@/lib/firebase', () => ({ auth: { get currentUser() { return { ...identity } } } }))
import { apiGet, apiPost } from '@/lib/api/client'
import { streamChat } from '@/lib/api/chat'
beforeEach(() => { setAIAccount(null); localStorage.clear(); identity.uid = 'alice' })
afterEach(() => vi.unstubAllGlobals())
function configure(provider: 'custom' | 'venice' | 'openai' = 'custom') {
  saveAISettings('alice', { provider, model: 'model-1', baseURL: provider === 'custom' ? 'https://example.com/v1' : '' })
  saveAIKey('alice', 'secret-key')
}
describe('AI credential boundaries', () => {
  it('uses the managed default for a formerly selected nonanonymized model', () => {
    saveAISettings('alice', { provider: 'venice', model: 'amazon-ergo-1-0', baseURL: '' })
    setAIAccount(null)
    expect(getAISettings('alice')).toEqual({ provider: 'default', model: '', baseURL: '' })
    expect(aiRequestHeaders('/api/ai/chat', 'alice')).toEqual({})
  })
  it('persists nonsecret account settings but requires a new key after account change or reload', () => {
    configure()
    expect(localStorage.getItem('argo:ai-settings:alice')).not.toContain('secret-key')
    expect(getAISettings('bob').provider).toBe('default')
    expect(hasAIKey('bob')).toBe(false)
    expect(getAISettings('alice').provider).toBe('default')
    expect(hasAIKey('alice')).toBe(false)
    expect(aiRequestHeaders('/api/ai/chat', 'alice')).toEqual({})
  })
  it('whitelists persisted fields even if caller supplies a secret property', () => {
    saveAISettings('alice', { provider: 'venice', model: '', baseURL: '', key: 'must-not-persist' } as any)
    expect(localStorage.getItem('argo:ai-settings:alice')).not.toContain('must-not-persist')
  })
  it('clears keys on endpoint change, provider change, removal and sign-out', () => {
    configure()
    saveAISettings('alice', { provider: 'custom', model: 'm', baseURL: 'https://other.example/v1' })
    expect(hasAIKey('alice')).toBe(false)
    saveAIKey('alice', 'secret')
    saveAISettings('alice', { provider: 'venice', model: '', baseURL: '' })
    expect(hasAIKey('alice')).toBe(false)
    saveAIKey('alice', 'secret')
    removeAIKey('alice')
    expect(hasAIKey('alice')).toBe(false)
    saveAIKey('alice', 'secret')
    setAIAccount(null)
    expect(hasAIKey('alice')).toBe(false)
  })
  it('sends only a model override for the default provider', () => {
    saveAISettings('alice', { provider: 'default', model: 'server-model', baseURL: '' })
    expect(aiRequestHeaders('/api/ai/chat', 'alice')).toEqual({ 'X-Argo-AI-Model': 'server-model' })
  })
  it('allows OpenAI catalog access without a model but blocks inference', () => {
    configure('openai')
    saveAISettings('alice', { provider: 'openai', model: '', baseURL: '' })
    expect(aiRequestHeaders('/api/ai/models', 'alice')['X-Argo-AI-Key']).toBe('secret-key')
    expect(() => aiRequestHeaders('/api/ai/chat', 'alice')).toThrow(/model ID/)
  })
  it.each(['http://example.com/v1', 'https://user:password@example.com', 'https://example.com?key=secret'])('rejects unsafe endpoint %s', baseURL => {
    expect(() => saveAISettings('alice', { provider: 'custom', model: '', baseURL })).toThrow()
  })
  it('blocks missing personal keys without fallback fetches', async () => {
    configure(); removeAIKey('alice')
    const fetchMock = vi.fn(); vi.stubGlobal('fetch', fetchMock)
    await expect(apiPost('/api/ai/summary', {})).rejects.toThrow(/Re-enter/)
    expect(fetchMock).not.toHaveBeenCalled()
  })
})
describe('browser headers', () => {
  it.each(['/api/ai/summary', '/api/ai/daily-prompt', '/api/ai/models'])('attaches BYOK on %s', async path => {
    configure()
    const fetchMock = vi.fn().mockResolvedValue(new Response('{}')); vi.stubGlobal('fetch', fetchMock)
    if (path.endsWith('models')) await apiGet(path); else await apiPost(path, {})
    expect(fetchMock.mock.calls[0][1].headers).toMatchObject({
      'X-Argo-AI-Provider': 'custom', 'X-Argo-AI-Model': 'model-1',
      'X-Argo-AI-Key': 'secret-key', 'X-Argo-AI-Base-URL': 'https://example.com/v1',
    })
  })
  it.each(['/api/ai/transcribe', '/api/ai/embeddings', '/api/rag/index', '/api/rag/search/semantic', '/api/media/upload-urls', 'https://evil.example/api/ai/chat'])('excludes %s even with an expired key', path => {
    configure(); expect(aiRequestHeaders(path, 'alice')).toEqual({})
    removeAIKey('alice'); expect(aiRequestHeaders(path, 'alice')).toEqual({})
  })
  it('includes BYOK on streaming chat and its 401 retry', async () => {
    configure('venice')
    const fetchMock = vi.fn().mockResolvedValueOnce(new Response(null, { status: 401 }))
      .mockResolvedValueOnce(new Response('data: [DONE]\n\n'))
    vi.stubGlobal('fetch', fetchMock)
    await streamChat('chat', 'hello', undefined, { onDelta: vi.fn() })
    expect(fetchMock).toHaveBeenCalledTimes(2)
    for (const [, init] of fetchMock.mock.calls) expect(init.headers['X-Argo-AI-Key']).toBe('secret-key')
  })
  it('redacts upstream AI error bodies', async () => {
    configure(); vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response('secret-key', { status: 400 })))
    await expect(apiGet('/api/ai/models')).rejects.toThrow('AI request failed (400)')
  })
})

it('does not mix one account token with another account BYOK after async token retrieval', async () => {
  configure()
  const fetchMock = vi.fn()
  vi.stubGlobal('fetch', fetchMock)
  identity.getIdToken.mockImplementationOnce(async () => { identity.uid = 'bob'; return 'alice-token' })
  await expect(apiPost('/api/ai/summary', {})).rejects.toThrow(/Account changed/)
  expect(fetchMock).not.toHaveBeenCalled()
})

it.each([
  '{broken-json',
  JSON.stringify({ provider: 'unknown', model: '', baseURL: '' }),
  JSON.stringify({ provider: 'venice' }),
  '',
])('blocks corrupt stored preferences until explicitly saved: %s', async raw => {
  localStorage.setItem('argo:ai-settings:alice', raw)
  const fetchMock = vi.fn()
  vi.stubGlobal('fetch', fetchMock)
  for (const path of ['/api/ai/summary', '/api/ai/daily-prompt', '/api/ai/chat', '/api/ai/models']) {
    expect(() => aiRequestHeaders(path, 'alice')).toThrow(/Saved AI settings are invalid/)
  }
  await expect(apiPost('/api/ai/summary', {})).rejects.toThrow(/Saved AI settings are invalid/)
  expect(fetchMock).not.toHaveBeenCalled()
  expect(aiRequestHeaders('/api/ai/embeddings', 'alice')).toEqual({})
  saveAIKey('alice', 'personal-key')
  expect(() => aiRequestHeaders('/api/ai/chat', 'alice')).toThrow(/Saved AI settings are invalid/)
  expect(() => saveAISettings('alice', { provider: 'custom', model: '', baseURL: '' })).toThrow()
  expect(() => aiRequestHeaders('/api/ai/chat', 'alice')).toThrow(/Saved AI settings are invalid/)
  expect(aiRequestHeaders('/api/ai/chat', 'bob')).toEqual({})
  expect(() => aiRequestHeaders('/api/ai/chat', 'alice')).toThrow(/Saved AI settings are invalid/)
  saveAISettings('alice', { provider: 'default', model: '', baseURL: '' })
  expect(aiRequestHeaders('/api/ai/chat', 'alice')).toEqual({})
})
