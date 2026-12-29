import type { NextRequest } from 'next/server'
import { proxyVaultRoute } from '../_lib/proxy'

export function POST(req: NextRequest) {
  return proxyVaultRoute(req, { route: 'markdown', method: 'POST' })
}
