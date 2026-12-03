import { NextRequest, NextResponse } from 'next/server'
import { forwardAIHeaders } from '@/lib/ai/proxyHeaders'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'
export const dynamic = 'force-dynamic'

export async function GET(req: NextRequest) {
  const authorization = req.headers.get('authorization')
  if (!authorization) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })
  try {
    const res = await fetch(`${API_URL}/v1/ai/models`, {
      headers: { authorization, ...forwardAIHeaders(req.headers) },
      cache: 'no-store',
    })
    return new NextResponse(await res.text(), {
      status: res.status,
      headers: { 'content-type': 'application/json', 'cache-control': 'no-store' },
    })
  } catch {
    return NextResponse.json({ error: 'upstream_unreachable' }, { status: 502 })
  }
}
