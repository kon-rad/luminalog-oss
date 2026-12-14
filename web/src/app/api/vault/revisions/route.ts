import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

// POST /v1/vault/revisions: commit one revision and its catalog delta.
export function POST(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'revisions', method: 'POST', device: true })
}
