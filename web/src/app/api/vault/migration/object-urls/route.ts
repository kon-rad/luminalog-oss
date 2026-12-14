import type { NextRequest } from 'next/server'
import { forward, isUuid } from '../forward'

// POST /api/vault/migration/object-urls?runId=<uuid> -> POST /v1/vault/object-urls.
// Signed URLs for the migrator. Unlike the general object URL proxy, this one
// states the vault format (required for a put) and names the migration run in
// the body (required for a put once old writers are fenced). The run ID comes
// from the query string because the object store client does not know about
// runs. The object bytes never pass through here.
export function POST(req: NextRequest) {
  return forward(req, {
    upstream: '/v1/vault/object-urls',
    body: (raw, request) => {
      const runId = new URL(request.url).searchParams.get('runId')
      if (!isUuid(runId)) return null
      try {
        const parsed: unknown = JSON.parse(raw)
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null
        return JSON.stringify({ ...parsed, migrationRunId: runId })
      } catch {
        return null
      }
    },
  })
}
