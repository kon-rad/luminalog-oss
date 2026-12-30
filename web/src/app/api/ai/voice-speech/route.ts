import { forwardAIHeaders } from '@/lib/ai/proxyHeaders'
import { NextRequest, NextResponse } from 'next/server'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'

export const dynamic = 'force-dynamic'

/**
 * Same-origin proxy for hosted open-source Kokoro speech synthesis
 * (`POST /v1/ai/voice-speech`). Forwards the caller's Firebase ID token and
 * allowance headers so spoken persona replies are metered per character under
 * the caller's account without exposing cross-origin calls.
 */
export async function POST(req: NextRequest) {
  const auth = req.headers.get('authorization')
  if (!auth) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })

  try {
    const body = await req.text()
    const upstream = await fetch(`${API_URL}/v1/ai/voice-speech`, {
      method: 'POST',
      headers: {
        ...forwardAIHeaders(req.headers),
        authorization: auth,
        'content-type': 'application/json',
      },
      signal: req.signal,
      body,
      cache: 'no-store',
    })

    const headers: Record<string, string> = {
      'content-type': upstream.headers.get('content-type') ?? 'application/octet-stream',
      'cache-control': 'no-store',
    }
    const sampleRate = upstream.headers.get('x-audio-sample-rate')
    if (sampleRate) headers['x-audio-sample-rate'] = sampleRate

    return new Response(upstream.body, {
      status: upstream.status,
      headers,
    })
  } catch {
    return NextResponse.json({ error: 'upstream_unreachable' }, { status: 502 })
  }
}
