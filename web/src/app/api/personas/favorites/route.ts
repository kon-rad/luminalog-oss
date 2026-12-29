export const dynamic = 'force-dynamic'

export async function GET(request: Request) {
  const authorization = request.headers.get('authorization')
  if (!authorization) return new Response(null, { status: 401 })
  const base = process.env.API_URL ?? 'https://api.luminalog.com'
  const upstream = await fetch(base + '/v1/personas', {
    headers: { authorization }, cache: 'no-store', signal: request.signal,
  })
  if (!upstream.ok) return new Response(null, { status: upstream.status })
  const { personas } = await upstream.json()
  if (!Array.isArray(personas)) return new Response(null, { status: 502 })
  const ids = personas.filter(p => p?.isFavorite === true && typeof p.id === 'string').map(p => p.id)
  return Response.json({ ids }, { headers: { 'cache-control': 'private, no-store' } })
}
