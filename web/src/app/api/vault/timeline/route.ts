import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

// GET /v1/vault/timeline?type=&limit=&before=: newest-first refs, 20 a page.
export function GET(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'timeline', method: 'GET', query: ['type', 'limit', 'before'] })
}
