import { afterEach, describe, expect, it, vi } from 'vitest'
import { NextRequest } from 'next/server'
import { POST as summary } from '@/app/api/ai/summary/route'
import { POST as dailyPrompt } from '@/app/api/ai/daily-prompt/route'
import { POST as chat } from '@/app/api/ai/chat/route'
import { GET as models } from '@/app/api/ai/models/route'
const credentials = { 'X-Argo-AI-Provider': 'custom', 'X-Argo-AI-Model': 'm', 'X-Argo-AI-Key': 'private-key', 'X-Argo-AI-Base-URL': 'https://example.com/v1' }
afterEach(() => { vi.unstubAllGlobals(); vi.restoreAllMocks() })
describe('text AI proxies', () => {
  it.each([['summary', summary], ['daily-prompt', dailyPrompt], ['chat', chat], ['models', models]] as const)('forwards BYOK and auth on %s', async (name, handler) => {
    const fetchMock = vi.fn().mockResolvedValue(new Response('{}')); vi.stubGlobal('fetch', fetchMock)
    const res = await handler(new NextRequest(`http://localhost/api/ai/${name}`, {
      method: name === 'models' ? 'GET' : 'POST',
      headers: { ...credentials, authorization: 'Bearer token', 'x-unrelated-secret': 'do-not-forward' },
      ...(name === 'models' ? {} : { body: '{}' }),
    }))
    expect(res.status).toBe(200)
    const [url, init] = fetchMock.mock.calls[0]
    expect(url).toMatch(new RegExp(`/v1/ai/${name}$`))
    expect(init.headers).toMatchObject({ ...credentials, authorization: 'Bearer token' })
    expect(init.headers).not.toHaveProperty('x-unrelated-secret')
    expect(init.cache).toBe('no-store')
  })
  it('rejects unauthenticated discovery', async () => {
    const fetchMock = vi.fn(); vi.stubGlobal('fetch', fetchMock)
    expect((await models(new NextRequest('http://localhost/api/ai/models'))).status).toBe(401)
    expect(fetchMock).not.toHaveBeenCalled()
  })
  it.each([summary, dailyPrompt, chat, models])('does not log exceptions containing secrets', async handler => {
    vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('private-key')))
    const log = vi.spyOn(console, 'error').mockImplementation(() => {})
    const res = await handler(new NextRequest('http://localhost/api/ai/models', { headers: { authorization: 'Bearer token' } }))
    expect(res.status).toBe(502); expect(log).not.toHaveBeenCalled()
    expect(await res.text()).not.toContain('private-key')
  })
})
