import { NextRequest, NextResponse } from 'next/server'

export const dynamic = 'force-dynamic'

const MAX_IMAGE_BYTES = 10 * 1024 * 1024
const FETCH_TIMEOUT_MS = 8_000
const MAX_REDIRECTS = 2

const ALLOWED_IMAGE_TYPES = new Set(['image/jpeg', 'image/png', 'image/webp'])

/**
 * Only allow fetching verified public persona portrait hosts over HTTPS.
 * Prevents SSRF while letting the browser load portraits into a CORS-clean
 * Canvas for client-side MediaPipe landmarking and talking-head animation.
 */
export function parseAllowedPersonaImageUrl(raw: string | null): URL | null {
  if (!raw || raw.length > 2048) return null
  let url: URL
  try {
    url = new URL(raw)
  } catch {
    return null
  }
  if (url.protocol !== 'https:' || url.username || url.password || url.port) return null
  const host = url.hostname.toLowerCase()
  if (host === 'augmi-ai-gen.s3.us-east-1.amazonaws.com') {
    return url.pathname.startsWith('/personas/') && !url.pathname.includes('..') ? url : null
  }
  if (host === 'upload.wikimedia.org') {
    return !url.pathname.includes('..') ? url : null
  }
  return null
}

async function fetchAllowlisted(initial: URL, signal: AbortSignal): Promise<Response | null> {
  let current = initial
  for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
    const res = await fetch(current.toString(), {
      method: 'GET',
      redirect: 'manual',
      headers: {
        accept: 'image/webp,image/jpeg,image/png,*/*;q=0.1',
        'user-agent': 'ArgoJournalWeb/1.0 (+https://myargoquest.com)',
      },
      signal,
    })
    if (res.status >= 300 && res.status < 400) {
      const location = res.headers.get('location')
      if (!location || hop === MAX_REDIRECTS) return null
      let resolved: string
      try {
        resolved = new URL(location, current).toString()
      } catch {
        return null
      }
      const next = parseAllowedPersonaImageUrl(resolved)
      if (!next) return null
      current = next
      continue
    }
    return res
  }
  return null
}

export async function GET(req: NextRequest) {
  const auth = req.headers.get('authorization')
  if (!auth || !auth.startsWith('Bearer ')) {
    return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })
  }
  const target = parseAllowedPersonaImageUrl(req.nextUrl.searchParams.get('url'))
  if (!target) {
    return NextResponse.json({ error: 'invalid_image_url' }, { status: 400 })
  }

  const controller = new AbortController()
  const onAbort = () => controller.abort()
  req.signal.addEventListener('abort', onAbort, { once: true })
  const timer = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS)

  try {
    const upstream = await fetchAllowlisted(target, controller.signal)
    if (!upstream || !upstream.ok) {
      return NextResponse.json({ error: 'image_unavailable' }, { status: upstream?.status === 404 ? 404 : 502 })
    }
    const rawType = (upstream.headers.get('content-type') ?? '').split(';')[0].trim().toLowerCase()
    if (!ALLOWED_IMAGE_TYPES.has(rawType)) {
      return NextResponse.json({ error: 'unsupported_media_type' }, { status: 415 })
    }
    const declaredLen = Number(upstream.headers.get('content-length') ?? '0')
    if (Number.isFinite(declaredLen) && declaredLen > MAX_IMAGE_BYTES) {
      return NextResponse.json({ error: 'image_too_large' }, { status: 413 })
    }
    const buf = await upstream.arrayBuffer()
    if (buf.byteLength === 0 || buf.byteLength > MAX_IMAGE_BYTES) {
      return NextResponse.json({ error: 'image_too_large' }, { status: 413 })
    }
    return new Response(buf, {
      status: 200,
      headers: {
        'content-type': rawType,
        'cache-control': 'private, max-age=3600',
        'x-content-type-options': 'nosniff',
      },
    })
  } catch {
    return NextResponse.json({ error: 'image_unavailable' }, { status: 502 })
  } finally {
    clearTimeout(timer)
    req.signal.removeEventListener('abort', onAbort)
  }
}
