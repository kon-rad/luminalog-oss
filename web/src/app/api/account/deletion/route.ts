import { NextRequest, NextResponse } from 'next/server'
import { ACCOUNT_DELETION_AVAILABLE } from '@/lib/account-deletion/availability'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'

/** Forward the signed-in user's deletion request. The API deletes the account in this one call. */
export async function POST(req: NextRequest) {
  if (!ACCOUNT_DELETION_AVAILABLE) return NextResponse.json({ error: 'deletion_unavailable' }, { status: 503 })
  const authorization = req.headers.get('authorization')
  if (!authorization) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })
  try {
    const body = await req.text()
    const response = await fetch(`${API_URL}/v1/account/deletion`, {
      method: 'POST', headers: { authorization, ...(body ? { 'content-type': 'application/json' } : {}) },
      ...(body ? { body } : {}), cache: 'no-store',
    })
    return new NextResponse(await response.text(), {
      status: response.status,
      headers: { 'content-type': response.headers.get('content-type') ?? 'application/json' },
    })
  } catch {
    return NextResponse.json({ error: 'upstream_unreachable' }, { status: 502 })
  }
}
