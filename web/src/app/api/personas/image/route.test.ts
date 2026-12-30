import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { NextRequest } from 'next/server'
import { GET, parseAllowedPersonaImageUrl } from './route'

describe('GET /api/personas/image', () => {
  const fetchMock = vi.fn()

  beforeEach(() => {
    fetchMock.mockReset()
    vi.stubGlobal('fetch', fetchMock)
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it('only allows HTTPS URLs on verified persona portrait hosts', () => {
    expect(
      parseAllowedPersonaImageUrl('https://augmi-ai-gen.s3.us-east-1.amazonaws.com/personas/aristotle/1.jpg'),
    ).not.toBeNull()
    expect(
      parseAllowedPersonaImageUrl('https://upload.wikimedia.org/wikipedia/commons/a/ae/Aristotle_Altemps_Inv8575.jpg'),
    ).not.toBeNull()

    expect(parseAllowedPersonaImageUrl('http://augmi-ai-gen.s3.us-east-1.amazonaws.com/personas/a/1.jpg')).toBeNull()
    expect(parseAllowedPersonaImageUrl('https://augmi-ai-gen.s3.us-east-1.amazonaws.com/private/secret.jpg')).toBeNull()
    expect(parseAllowedPersonaImageUrl('https://169.254.169.254/latest/meta-data/')).toBeNull()
    expect(parseAllowedPersonaImageUrl('https://evil.example/portrait.jpg')).toBeNull()
    expect(parseAllowedPersonaImageUrl('https://user:pass@upload.wikimedia.org/a.jpg')).toBeNull()
  })

  it('returns 401 without Bearer auth and 400 on disallowed URLs', async () => {
    const unauth = await GET(new NextRequest('http://localhost/api/personas/image?url=https://upload.wikimedia.org/a.jpg'))
    expect(unauth.status).toBe(401)

    const bad = await GET(
      new NextRequest('http://localhost/api/personas/image?url=https://evil.example/x.jpg', {
        headers: { authorization: 'Bearer tok' },
      }),
    )
    expect(bad.status).toBe(400)
    expect(fetchMock).not.toHaveBeenCalled()
  })

  it('proxies allowlisted images and blocks redirects to non-allowlisted hosts', async () => {
    const bytes = new Uint8Array([0xff, 0xd8, 0xff, 0xe0])
    fetchMock.mockResolvedValueOnce(
      new Response(bytes, { status: 200, headers: { 'content-type': 'image/jpeg' } }),
    )
    const ok = await GET(
      new NextRequest(
        'http://localhost/api/personas/image?url=' +
          encodeURIComponent('https://augmi-ai-gen.s3.us-east-1.amazonaws.com/personas/aristotle/1.jpg'),
        { headers: { authorization: 'Bearer tok' } },
      ),
    )
    expect(ok.status).toBe(200)
    expect(ok.headers.get('content-type')).toBe('image/jpeg')
    expect(new Uint8Array(await ok.arrayBuffer())).toEqual(bytes)

    fetchMock.mockResolvedValueOnce(
      new Response(null, { status: 302, headers: { location: 'https://evil.example/ssrf.jpg' } }),
    )
    const blockedRedirect = await GET(
      new NextRequest(
        'http://localhost/api/personas/image?url=' + encodeURIComponent('https://upload.wikimedia.org/a.jpg'),
        { headers: { authorization: 'Bearer tok' } },
      ),
    )
    expect(blockedRedirect.status).toBe(502)
  })
})
