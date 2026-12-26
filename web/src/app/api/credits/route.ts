import { NextRequest, NextResponse } from 'next/server'
import { forwardCreditsHeaders } from '@/lib/credits/headers'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'
export const dynamic = 'force-dynamic'

// Same-origin proxy for the account's monthly AI allowance (GET /v1/credits).
// The upstream status passes through unchanged, so a 404 from a server that
// predates the endpoint reaches the browser as a 404 and the UI stays hidden.
export async function GET(req: NextRequest) {
  const authorization = req.headers.get('authorization')
  if (!authorization) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })
  try {
    const res = await fetch(`${API_URL}/v1/credits`, {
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
