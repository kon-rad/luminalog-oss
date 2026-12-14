import type { NextRequest } from 'next/server'
import { forward } from './forward'

// POST /api/vault/migration -> POST /v1/vault/migration.
// One action of a migration run: start, checkpoint, counts, fence, switch,
// rollback or fail. The API answers 403 for an account that is not on its
// migration allow-list, before it does anything else.
export function POST(req: NextRequest) {
  return forward(req, { upstream: '/v1/vault/migration', deviceId: true })
}
