import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

// POST /v1/vault/migration: one action of a migration run (start, checkpoint,
// counts, fence, switch, rollback or fail). The API answers 403 for an account
// that is not on its migration allow-list, before it does anything else.
export function POST(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'migration', method: 'POST', device: true })
}
