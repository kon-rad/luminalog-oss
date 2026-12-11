import { NextRequest, NextResponse } from 'next/server'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'

export async function POST(req: NextRequest) {
  const authorization = req.headers.get('authorization')
  if (!authorization) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })
  try {
    const res = await fetch(`${API_URL}/v1/auth/siws/reauth`, {
      method: 'POST', headers: { authorization, 'content-type': 'application/json' },
      body: await req.text(), cache: 'no-store',
    })
    return new NextResponse(await res.text(), {
      status: res.status, headers: { 'content-type': res.headers.get('content-type') ?? 'application/json' },
    })
  } catch {
    return NextResponse.json({ error: 'upstream_unreachable' }, { status: 502 })
  }
}
