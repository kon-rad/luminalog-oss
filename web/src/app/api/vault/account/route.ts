import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

// GET /v1/vault/account: which store the caller's journal is on, and the vault head.
export function GET(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'account', method: 'GET' })
}
