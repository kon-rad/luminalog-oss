import { NextRequest, NextResponse } from 'next/server'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'

// Same-origin proxy so the browser never calls the API cross-origin (no CORS).
// Forwards only the caller's Firebase ID token, the client's vault format
// version and the JSON body to the backend's authed POST
// /v1/vault/object-urls, which answers with signed URLs
// for the caller's own vault objects. The object bytes never pass through
// here: the browser sends them straight to storage with the signed URL.
export async function POST(req: NextRequest) {
  const auth = req.headers.get('authorization')
  if (!auth) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })

  try {
    const body = await req.text()
    const headers: Record<string, string> = { authorization: auth, 'content-type': 'application/json' }
    // The API refuses to sign a write for a client whose format version it
    // cannot see (426 client_update_required), so this one header is passed on.
    const format = req.headers.get('x-argo-vault-format')
    if (format) headers['x-argo-vault-format'] = format
    const res = await fetch(`${API_URL}/v1/vault/object-urls`, {
      method: 'POST',
      headers,
      body,
      signal: req.signal,
      cache: 'no-store',
    })
    const resBody = await res.text()
    return new NextResponse(resBody, {
      status: res.status,
      headers: {
        'content-type': res.headers.get('content-type') ?? 'application/json',
        // Signed URLs are credentials for 15 minutes. Never store them.
        'cache-control': 'no-store',
      },
    })
  } catch (err) {
    console.error('[api/vault/object-urls] proxy failed', err)
    return NextResponse.json({ error: 'upstream_unreachable' }, { status: 502 })
  }
}
