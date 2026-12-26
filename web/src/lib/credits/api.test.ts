import { beforeEach, describe, expect, it, vi } from 'vitest'

const getIdToken = vi.fn()
vi.mock('../firebase', () => ({
  auth: { get currentUser() { return { getIdToken } } },
}))

import { fetchCredits, fetchCreditsUsage, parseCreditsSummary } from './api'

// The contract example for GET /v1/credits.
const summary = {
  tier: 'pro',
  allowanceCredits: 2000,
  usedCredits: 412.5,
  remainingCredits: 1587.5,
  userUsedCredits: 300.25,
  backgroundUsedCredits: 112.25,
  backgroundReserveCredits: 300,
  periodStartMs: 1765756800000,
  resetsAtMs: 1768435200000,
  catalog: { pro: { allowanceCredits: 2000 }, pro_plus: { allowanceCredits: 6000 } },
}

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status })

beforeEach(() => {
  getIdToken.mockReset()
  getIdToken.mockResolvedValue('token')
  vi.unstubAllGlobals()
})

describe('fetchCredits', () => {
  it('GETs the proxy route with auth and the capability header, and returns the contract body', async () => {
    const fetchMock = vi.fn().mockResolvedValue(json(summary))
    vi.stubGlobal('fetch', fetchMock)

    expect(await fetchCredits()).toEqual(summary)
    const [url, init] = fetchMock.mock.calls[0]
    expect(url).toBe('/api/credits')
    expect(init.method).toBe('GET')
    expect(init.headers).toMatchObject({ authorization: 'Bearer token', 'X-Argo-Capabilities': 'credits' })
    // Reading the allowance is not an AI call.
    expect(init.headers).not.toHaveProperty('X-Argo-Operation-Id')
  })

  it('returns the free tier with zeroed numbers and null period fields', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(json({
      tier: 'free', allowanceCredits: 0, usedCredits: 0, remainingCredits: 0, userUsedCredits: 0,
      backgroundUsedCredits: 0, backgroundReserveCredits: 0, periodStartMs: null, resetsAtMs: null, catalog: {},
    })))
    const credits = await fetchCredits()
    expect(credits?.tier).toBe('free')
    expect(credits?.resetsAtMs).toBeNull()
    expect(credits?.periodStartMs).toBeNull()
  })

  it.each([
    ['a 404 from a server without the endpoint', () => json({ error: 'not_found' }, 404)],
    ['a 500', () => json({ error: 'boom' }, 500)],
    ['a 502 from the proxy', () => json({ error: 'upstream_unreachable' }, 502)],
    ['a body with no tier', () => json({ allowanceCredits: 2000 })],
    ['a body with an unknown tier', () => json({ ...summary, tier: 'gold' })],
    ['a body that is not JSON', () => new Response('<html>', { status: 200 })],
  ])('resolves to null on %s', async (_name, response) => {
    vi.stubGlobal('fetch', vi.fn().mockImplementation(async () => response()))
    expect(await fetchCredits()).toBeNull()
  })

  it('resolves to null when the network or sign-in fails', async () => {
    vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('offline')))
    expect(await fetchCredits()).toBeNull()

    getIdToken.mockRejectedValue(new Error('no user'))
    expect(await fetchCredits()).toBeNull()
  })
})

describe('parseCreditsSummary', () => {
  it('ignores a legacy `mode` field and any other extra field', () => {
    expect(parseCreditsSummary({ ...summary, mode: 'off', extra: true })).toEqual(summary)
  })

  it('zeroes non-numeric numbers and drops malformed catalog entries', () => {
    const parsed = parseCreditsSummary({ tier: 'pro_plus', allowanceCredits: '6000', catalog: { pro: { allowanceCredits: 'x' }, pro_plus: { allowanceCredits: 6000 } } })
    expect(parsed).toMatchObject({ tier: 'pro_plus', allowanceCredits: 0, remainingCredits: 0, resetsAtMs: null })
    expect(parsed?.catalog).toEqual({ pro_plus: { allowanceCredits: 6000 } })
  })

  it('rejects non-objects', () => {
    expect(parseCreditsSummary(null)).toBeNull()
    expect(parseCreditsSummary('pro')).toBeNull()
  })
})

describe('fetchCreditsUsage', () => {
  const item = { id: 'abc', atMs: 1765800000000, feature: 'chat', origin: 'user', credits: 1.22, model: 'deepseek-v4-1-flash-uncensored' }

  it('requests a page with limit and before, and returns the contract body', async () => {
    const fetchMock = vi.fn().mockResolvedValue(json({ items: [item], nextBefore: 1765790000000 }))
    vi.stubGlobal('fetch', fetchMock)

    expect(await fetchCreditsUsage({ limit: 50, before: 1765800000000 })).toEqual({ items: [item], nextBefore: 1765790000000 })
    expect(fetchMock.mock.calls[0][0]).toBe('/api/credits/usage?limit=50&before=1765800000000')
  })

  it('defaults to 50 rows and no cursor', async () => {
    const fetchMock = vi.fn().mockResolvedValue(json({ items: [] }))
    vi.stubGlobal('fetch', fetchMock)

    expect(await fetchCreditsUsage()).toEqual({ items: [], nextBefore: null })
    expect(fetchMock.mock.calls[0][0]).toBe('/api/credits/usage?limit=50')
  })

  it('skips malformed rows and normalises the rest', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(json({
      items: [item, { id: 7 }, null, { id: 'b', atMs: 1, origin: 'background', credits: 'x' }],
      nextBefore: 'soon',
    })))
    expect(await fetchCreditsUsage()).toEqual({
      items: [item, { id: 'b', atMs: 1, feature: 'other', origin: 'background', credits: 0, model: null }],
      nextBefore: null,
    })
  })

  it('throws on failure so the list can offer a retry', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(json({ error: 'boom' }, 500)))
    await expect(fetchCreditsUsage()).rejects.toThrow(/500/)
  })
})
