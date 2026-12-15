import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

// POST /v1/vault/object-urls: signed URLs for the caller's own vault objects.
// The API refuses to sign a write for a client whose format version it cannot
// see (426 client_update_required), so that header is passed on. The object
// bytes never pass through here: the browser sends them straight to storage
// with the signed URL. Signed URLs are credentials for 15 minutes: the answer
// is never stored.
export function POST(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'object-urls', method: 'POST' })
}
