import { NextRequest, NextResponse } from 'next/server'

const API_URL = process.env.API_URL ?? 'https://api.luminalog.com'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const DEVICE_ID = /^[A-Za-z0-9_-]{1,128}$/

/** The vault format this web build writes. The API refuses a vault write that does not state it. */
export const VAULT_FORMAT = '1'

export function isUuid(value: unknown): value is string {
  return typeof value === 'string' && UUID.test(value)
}

export interface ForwardOptions {
  /** Path on the API, for example `/v1/vault/migration`. */
  upstream: string
  /** Forward the caller's X-Argo-Device-Id (checked for shape). */
  deviceId?: boolean
  /** Replace the body. Return null to refuse the request as malformed. */
  body?: (raw: string, req: NextRequest) => string | null
}

// Same-origin proxy for the migration screen, so the browser never calls the
// API cross-origin (no CORS). It forwards the caller's Firebase ID token and
// the JSON body, and states the vault format. The API decides everything: who
// may migrate, and what each run may do. Nothing here is logged except a
// failure to reach the API.
export async function forward(req: NextRequest, options: ForwardOptions): Promise<NextResponse> {
  const authorization = req.headers.get('authorization')
  if (!authorization) return NextResponse.json({ error: 'unauthenticated' }, { status: 401 })

  const headers: Record<string, string> = {
    authorization,
    'content-type': 'application/json',
    'x-argo-vault-format': VAULT_FORMAT,
  }
  if (options.deviceId) {
    const deviceId = req.headers.get('x-argo-device-id')
    if (!deviceId || !DEVICE_ID.test(deviceId)) return NextResponse.json({ error: 'invalid_request' }, { status: 400 })
    headers['x-argo-device-id'] = deviceId
  }

  try {
    const raw = await req.text()
    const body = options.body ? options.body(raw, req) : raw
    if (body === null) return NextResponse.json({ error: 'invalid_request' }, { status: 400 })
    const res = await fetch(`${API_URL}${options.upstream}`, {
      method: 'POST',
      headers,
      body,
      signal: req.signal,
      cache: 'no-store',
    })
    return new NextResponse(await res.text(), {
      status: res.status,
      headers: {
        'content-type': res.headers.get('content-type') ?? 'application/json',
        'cache-control': 'no-store',
      },
    })
  } catch (err) {
    console.error(`[api/vault/migration] proxy to ${options.upstream} failed`, err)
    return NextResponse.json({ error: 'upstream_unreachable' }, { status: 502 })
  }
}
