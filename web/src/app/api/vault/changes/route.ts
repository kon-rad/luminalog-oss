import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

// GET /v1/vault/changes?after=&limit=: catalog rows changed after a cursor.
export function GET(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'changes', method: 'GET', query: ['after', 'limit'] })
}
