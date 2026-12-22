import { NextRequest, NextResponse } from 'next/server'
import { forwardCreditsHeaders } from '@/lib/credits/headers'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'
export const dynamic = 'force-dynamic'

// Same-origin proxy for the metered-call list (GET /v1/credits/usage). Only the
// two documented query parameters are forwarded, and only as plain integers.
export async function GET(req: NextRequest) {
  const authorization = req.headers.get('authorization')
  if (!authorization) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })
  const params = new URLSearchParams()
  for (const name of ['limit', 'before']) {
    const value = req.nextUrl.searchParams.get(name)
    if (value && /^\d{1,16}$/.test(value)) params.set(name, value)
  }
  const query = params.toString()
  try {
    const res = await fetch(`${API_URL}/v1/credits/usage${query ? `?${query}` : ''}`, {
      headers: { ...forwardCreditsHeaders(req.headers), authorization },
      cache: 'no-store',
    })
    return new NextResponse(await res.text(), {
      status: res.status,
      headers: { 'content-type': res.headers.get('content-type') ?? 'application/json', 'cache-control': 'no-store' },
    })
  } catch {
    return NextResponse.json({ error: 'upstream_unreachable' }, { status: 502 })
  }
}
