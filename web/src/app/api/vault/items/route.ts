import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

// GET /v1/vault/items?ids=: refs by ID, at most 100.
export function GET(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'items', method: 'GET', query: ['ids'] })
}
