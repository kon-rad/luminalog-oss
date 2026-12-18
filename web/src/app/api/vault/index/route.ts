import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

// POST /v1/vault/index: select live files and links.
export function POST(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'index', method: 'POST' })
}
