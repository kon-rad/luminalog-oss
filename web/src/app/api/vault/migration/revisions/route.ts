import type { NextRequest } from 'next/server'
import { forward } from '../forward'

// POST /api/vault/migration/revisions -> POST /v1/vault/revisions.
// One committed vault revision and its catalog rows. The body names the
// migration run, which is what lets the commit through once old writers are fenced.
export function POST(req: NextRequest) {
  return forward(req, { upstream: '/v1/vault/revisions', deviceId: true })
}
