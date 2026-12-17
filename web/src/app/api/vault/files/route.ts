import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

// POST /v1/vault/files: save individually encrypted records.
export function POST(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'files', method: 'POST', device: true })
}
