import { NextRequest, NextResponse } from 'next/server'
import { ACCOUNT_DELETION_AVAILABLE } from '@/lib/account-deletion/availability'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'

async function proxy(req: NextRequest, method: 'GET' | 'POST') {
  if (method === 'POST' && !ACCOUNT_DELETION_AVAILABLE) return NextResponse.json({ error: 'deletion_unavailable' }, { status: 503 })
  const authorization = req.headers.get('authorization')
  const receipt = method === 'GET' ? req.headers.get('x-deletion-receipt') : null
  if (!authorization && !receipt) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })
  if (receipt && !/^[A-Za-z0-9_-]{43}$/.test(receipt)) return NextResponse.json({ error: 'invalid_receipt' }, { status: 400 })
  try {
    const body = method === 'POST' ? await req.text() : undefined
    const response = await fetch(`${API_URL}/v1/account/deletion`, {
      method, headers: { ...(authorization ? { authorization } : {}), ...(receipt ? { 'X-Deletion-Receipt': receipt } : {}), ...(body ? { 'content-type': 'application/json' } : {}) },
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
export async function GET(req: NextRequest) { return proxy(req, 'GET') }
export async function POST(req: NextRequest) { return proxy(req, 'POST') }
