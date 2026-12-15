import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../../_lib/proxy'

// TEMPORARY: the server-side account migration. Delete with the API route
// /v1/vault/migration/run.
//
// POST starts or continues the run and carries the account data key in its
// body. The body is passed on as it is and never read, stored or logged here.
// GET reports the run: state, stage and the counts of the current stage.
export function GET(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'migration/run', method: 'GET' })
}

export function POST(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'migration/run', method: 'POST' })
}
