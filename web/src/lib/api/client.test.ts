import { describe, it, expect, vi, beforeEach } from 'vitest'

const getIdToken = vi.fn()

vi.mock('../firebase', () => ({
  auth: {
    get currentUser() {
      return { getIdToken }
    },
  },
}))

import { apiGet, apiPost, AllowanceError, ProRequiredError, isAllowanceError, isProRequired } from './client'
import { aiRefusal, isAIRefused } from '@/lib/credits/refusal'

describe('apiPost 401 retry', () => {
  beforeEach(() => {
    getIdToken.mockReset()
    vi.unstubAllGlobals()
  })

  it('force-refreshes the token and retries once on a 401, resolving with the retried body', async () => {
    getIdToken.mockResolvedValueOnce('stale-token').mockResolvedValueOnce('fresh-token')
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(new Response(JSON.stringify({ error: 'unauthenticated' }), { status: 401 }))
      .mockResolvedValueOnce(new Response(JSON.stringify({ dek: 'ok' }), { status: 200 }))
    vi.stubGlobal('fetch', fetchMock)

    const result = await apiPost<{ dek: string }>('/api/keys/wrapped', {})

    expect(result).toEqual({ dek: 'ok' })
    expect(getIdToken).toHaveBeenNthCalledWith(1, false)
    expect(getIdToken).toHaveBeenNthCalledWith(2, true)
    expect(fetchMock).toHaveBeenCalledTimes(2)
  })

  it('throws when the retried request is still non-2xx', async () => {
    getIdToken.mockResolvedValue('token')
    const fetchMock = vi
      .fn()
      .mockResolvedValue(new Response(JSON.stringify({ error: 'unauthenticated' }), { status: 401 }))
    vi.stubGlobal('fetch', fetchMock)

    await expect(apiPost('/api/keys/wrapped', {})).rejects.toThrow(/401/)
    expect(fetchMock).toHaveBeenCalledTimes(2)
  })
})

describe('apiPost 402 -> ProRequiredError', () => {
  beforeEach(() => {
    getIdToken.mockReset()
    vi.unstubAllGlobals()
  })

  it('throws a typed ProRequiredError so callers can open the upgrade modal', async () => {
    getIdToken.mockResolvedValue('token')
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(
      new Response(JSON.stringify({ error: 'pro_required' }), { status: 402 }),
    ))

    await expect(apiPost('/api/ai/summary', {})).rejects.toBeInstanceOf(ProRequiredError)
  })

  it('does not retry a 402: paying is the fix, a fresh token is not', async () => {
    getIdToken.mockResolvedValue('token')
    const fetchMock = vi.fn().mockResolvedValue(
      new Response(JSON.stringify({ error: 'pro_required' }), { status: 402 }),
    )
    vi.stubGlobal('fetch', fetchMock)

    await expect(apiPost('/api/ai/summary', {})).rejects.toBeInstanceOf(ProRequiredError)
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })

  it('leaves other non-2xx failures as plain Errors', async () => {
    getIdToken.mockResolvedValue('token')
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(
      new Response(JSON.stringify({ error: 'boom' }), { status: 500 }),
    ))

    const err = await apiPost('/api/ai/summary', {}).catch((e) => e)
    expect(err).toBeInstanceOf(Error)
    expect(err).not.toBeInstanceOf(ProRequiredError)
  })

  it('isProRequired recognizes the error across the module boundary', async () => {
    getIdToken.mockResolvedValue('token')
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(
      new Response(JSON.stringify({ error: 'pro_required' }), { status: 402 }),
    ))

    const err = await apiPost('/api/ai/summary', {}).catch((e) => e)
    expect(isProRequired(err)).toBe(true)
    expect(isProRequired(new Error('nope'))).toBe(false)
  })
})

describe('402 allowance bodies', () => {
  beforeEach(() => {
    getIdToken.mockReset()
    getIdToken.mockResolvedValue('token')
    vi.unstubAllGlobals()
  })

  const stub402 = (body: unknown) => {
    const fetchMock = vi.fn().mockResolvedValue(
      new Response(typeof body === 'string' ? body : JSON.stringify(body), { status: 402 }),
    )
    vi.stubGlobal('fetch', fetchMock)
    return fetchMock
  }
  const exhausted = { error: 'allowance_exhausted', tier: 'pro', remainingCredits: 0, resetsAtMs: 1768435200000, upgradeTier: 'pro_plus' }

  it('maps allowance_exhausted to an AllowanceError carrying the parsed body, without retrying', async () => {
    const fetchMock = stub402(exhausted)
    const err = (await apiPost('/api/ai/summary', {}).catch((e) => e)) as AllowanceError
    expect(err).toBeInstanceOf(AllowanceError)
    expect(isAllowanceError(err)).toBe(true)
    expect(isProRequired(err)).toBe(false)
    expect(err.code).toBe('allowance_exhausted')
    expect(err.body).toEqual(exhausted)
    expect(err.origin).toBe('user')
    expect(fetchMock).toHaveBeenCalledTimes(1)
  })

  it('maps allowance_reserved and normalises missing or malformed fields', async () => {
    stub402({ error: 'allowance_reserved', tier: 'gold', remainingCredits: 'lots', upgradeTier: 'platinum' })
    const err = (await apiPost('/api/rag/index', {}, undefined, { origin: 'background' }).catch((e) => e)) as AllowanceError
    expect(isAllowanceError(err)).toBe(true)
    expect(err.body).toEqual({ error: 'allowance_reserved', tier: null, remainingCredits: 0, resetsAtMs: null, upgradeTier: null })
    expect(err.origin).toBe('background')
  })

  it.each([
    ['pro_required', { error: 'pro_required' }],
    ['an unknown code', { error: 'something_new' }],
    ['an empty object', {}],
    ['a non-JSON body', 'Payment Required'],
  ])('keeps ProRequiredError for %s', async (_name, body) => {
    stub402(body)
    const err = await apiPost('/api/ai/summary', {}).catch((e) => e)
    expect(err).toBeInstanceOf(ProRequiredError)
    expect(isAllowanceError(err)).toBe(false)
  })

  it('shows a refusal for a user action and stays quiet for reserved and background refusals', async () => {
    stub402(exhausted)
    const user = await apiPost('/api/ai/summary', {}).catch((e) => e)
    expect(aiRefusal(user)).toEqual({ kind: 'allowance_used', body: exhausted })

    stub402(exhausted)
    const background = await apiPost('/api/ai/summary', {}, undefined, { origin: 'background' }).catch((e) => e)
    expect(aiRefusal(background)).toBeNull()
    expect(isAIRefused(background)).toBe(true)

    stub402({ ...exhausted, error: 'allowance_reserved' })
    expect(aiRefusal(await apiPost('/api/ai/summary', {}).catch((e) => e))).toBeNull()

    stub402({ error: 'pro_required' })
    expect(aiRefusal(await apiPost('/api/ai/summary', {}).catch((e) => e))).toEqual({ kind: 'pro_required' })

    stub402({ error: 'pro_required' })
    const quietPro = await apiPost('/api/ai/daily-prompt', {}, undefined, { origin: 'background' }).catch((e) => e)
    expect(aiRefusal(quietPro)).toBeNull()
    expect(isAIRefused(quietPro)).toBe(true)

    expect(aiRefusal(new Error('boom'))).toBeNull()
    expect(isAIRefused(new Error('boom'))).toBe(false)
  })
})

describe('allowance request headers', () => {
  beforeEach(() => {
    getIdToken.mockReset()
    getIdToken.mockResolvedValue('token')
    vi.unstubAllGlobals()
  })

  const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
  const ok = () => new Response('{}', { status: 200 })
  const headersOf = (fetchMock: ReturnType<typeof vi.fn>, call = 0) => fetchMock.mock.calls[call][1].headers as Record<string, string>

  it('sends the capability header on every request, and no AI tags on a non-AI route', async () => {
    const fetchMock = vi.fn().mockImplementation(async () => ok())
    vi.stubGlobal('fetch', fetchMock)
    await apiGet('/api/keys/wrapped')
    expect(headersOf(fetchMock)['X-Argo-Capabilities']).toBe('credits')
    expect(headersOf(fetchMock)).not.toHaveProperty('X-Argo-Operation-Id')
    expect(headersOf(fetchMock)).not.toHaveProperty('X-Argo-AI-Origin')
  })

  it('gives an AI request an operation id and no origin header for a user action', async () => {
    const fetchMock = vi.fn().mockImplementation(async () => ok())
    vi.stubGlobal('fetch', fetchMock)
    await apiPost('/api/rag/search/semantic', { query: 'q' })
    expect(headersOf(fetchMock)['X-Argo-Capabilities']).toBe('credits')
    expect(headersOf(fetchMock)['X-Argo-Operation-Id']).toMatch(UUID)
    expect(headersOf(fetchMock)).not.toHaveProperty('X-Argo-AI-Origin')
  })

  it('marks a background call and keeps a caller-supplied operation id', async () => {
    const fetchMock = vi.fn().mockImplementation(async () => ok())
    vi.stubGlobal('fetch', fetchMock)
    const operationId = '3f2b8c1e-5d4a-4b6f-9a7c-0e1d2c3b4a59'
    await apiPost('/api/ai/summary', {}, undefined, { origin: 'background', operationId })
    expect(headersOf(fetchMock)['X-Argo-AI-Origin']).toBe('background')
    expect(headersOf(fetchMock)['X-Argo-Operation-Id']).toBe(operationId)
  })

  it('replaces an operation id that is not a UUID', async () => {
    const fetchMock = vi.fn().mockImplementation(async () => ok())
    vi.stubGlobal('fetch', fetchMock)
    await apiPost('/api/ai/summary', {}, undefined, { operationId: 'opening' })
    expect(headersOf(fetchMock)['X-Argo-Operation-Id']).toMatch(UUID)
  })

  it('reuses the operation id when the request is retried after a 401', async () => {
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(new Response('{}', { status: 401 }))
      .mockResolvedValueOnce(ok())
    vi.stubGlobal('fetch', fetchMock)
    await apiPost('/api/ai/summary', {})
    expect(fetchMock).toHaveBeenCalledTimes(2)
    expect(headersOf(fetchMock, 0)['X-Argo-Operation-Id']).toMatch(UUID)
    expect(headersOf(fetchMock, 1)['X-Argo-Operation-Id']).toBe(headersOf(fetchMock, 0)['X-Argo-Operation-Id'])
  })

  it('uses a new operation id for a separate action', async () => {
    const fetchMock = vi.fn().mockImplementation(async () => ok())
    vi.stubGlobal('fetch', fetchMock)
    await apiPost('/api/ai/summary', {})
    await apiPost('/api/ai/summary', {})
    expect(headersOf(fetchMock, 1)['X-Argo-Operation-Id']).not.toBe(headersOf(fetchMock, 0)['X-Argo-Operation-Id'])
  })
})

it('B04 pauses automatic requests before fetch while manual AI stays available', async () => {
  getIdToken.mockResolvedValue('synthetic')
  const fetchMock=vi.fn().mockResolvedValue(new Response('{}'))
  vi.stubGlobal('fetch',fetchMock)
  vi.stubGlobal('localStorage',{getItem:()=> 'off'})
  try {
    await expect(apiPost('/api/ai/summary',{},undefined,{origin:'background'})).rejects.toThrow(/paused/)
    expect(fetchMock).not.toHaveBeenCalled()
    await expect(apiPost('/api/ai/summary',{})).resolves.toEqual({})
    expect(fetchMock).toHaveBeenCalledOnce()
  } finally { vi.unstubAllGlobals() }
})
