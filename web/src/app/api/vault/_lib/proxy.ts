import { NextRequest, NextResponse } from 'next/server'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'

// Same-origin proxies for the vault routes, so the browser never calls the API
// cross-origin (no CORS). There is one proxy per API route, used by the sync
// engine and by the migration screen alike. Each forwards the caller's
// Firebase ID token and, on a POST, the content type, the client's vault format
// version, the device ID where the route reads it, and the JSON body (which
// carries `migrationRunId` during a migration). Nothing else that identifies
// the browser is passed on: no cookies, no other headers. The API takes the
// account from the token, never from the request, and decides everything.

/** The two request headers the vault routes read besides the token. */
const FORMAT_HEADER = 'x-argo-vault-format'
const DEVICE_HEADER = 'x-argo-device-id'

export interface VaultProxyOptions {
  /** Path under `/v1/vault`, for example `timeline`. */
  route: string
  method: 'GET' | 'POST'
  /** Query parameters passed through. Anything else in the query string is dropped. */
  query?: readonly string[]
  /** Forward `X-Argo-Device-Id` (the commit and migration routes read it). */
  device?: boolean
}

export async function proxyVaultRoute(req: NextRequest, options: VaultProxyOptions): Promise<NextResponse> {
  const auth = req.headers.get('authorization')
  if (!auth) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })

  try {
    const target = new URL(`${API_URL}/v1/vault/${options.route}`)
    if (options.query) {
      const given = new URL(req.url).searchParams
      for (const name of options.query) {
        const value = given.get(name)
        if (value !== null) target.searchParams.set(name, value)
      }
    }
    const headers: Record<string, string> = { authorization: auth }
    let body: string | undefined
    if (options.method === 'POST') {
      headers['content-type'] = 'application/json'
      const format = req.headers.get(FORMAT_HEADER)
      if (format) headers[FORMAT_HEADER] = format
      if (options.device) {
        const device = req.headers.get(DEVICE_HEADER)
        if (device) headers[DEVICE_HEADER] = device
      }
      body = await req.text()
    }
    const res = await fetch(target.toString(), {
      method: options.method,
      headers,
      body,
      signal: req.signal,
      cache: 'no-store',
    })
    return new NextResponse(await res.text(), {
      status: res.status,
      headers: {
        'content-type': res.headers.get('content-type') ?? 'application/json',
        // Account state and object keys of one user. Never store them.
        'cache-control': 'no-store',
      },
    })
  } catch (err) {
    console.error(`[api/vault/${options.route}] proxy failed`, err)
    return NextResponse.json({ error: 'upstream_unreachable' }, { status: 502 })
  }
}
