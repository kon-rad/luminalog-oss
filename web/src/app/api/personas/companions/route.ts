export const dynamic = 'force-dynamic'

export async function GET(request: Request) {
  const authorization = request.headers.get('authorization')
  if (!authorization) return Response.json({ error: 'unauthenticated' }, { status: 401 })
  const base = process.env.API_URL ?? 'https://api.luminalog.com'
  const upstream = await fetch(base + '/v1/personas/companions?gallery=1', {
    headers: { authorization }, cache: 'no-store', signal: request.signal,
  })
  return new Response(upstream.body, {
    status: upstream.status, headers: { 'content-type': 'application/json', 'cache-control': 'private, no-store' },
  })
}

export async function POST(request: Request) {
  const authorization = request.headers.get('authorization')
  if (!authorization) return Response.json({ error: 'unauthenticated' }, { status: 401 })
  const base = process.env.API_URL ?? 'https://api.luminalog.com'
  const upstream = await fetch(base + '/v1/personas/directory', {
    method: 'POST', headers: { authorization, 'content-type': 'application/json' },
    body: await request.text(), cache: 'no-store', signal: request.signal,
  })
  return new Response(upstream.body, {
    status: upstream.status, headers: { 'content-type': 'application/json', 'cache-control': 'private, no-store' },
  })
}
