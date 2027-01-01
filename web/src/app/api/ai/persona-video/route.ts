import { NextRequest } from 'next/server'

export async function POST(req: NextRequest) {
  const authorization = req.headers.get('authorization')
  if (!authorization) return new Response(null, {status:401})
  const body = await req.text()
  if (body.length > 800000) return new Response(null, {status:413})
  try {
    const upstream = await fetch((process.env.API_URL ?? 'https://api.luminalog.com') + '/v1/ai/persona-video', {
      method:'POST', body, signal:req.signal, cache:'no-store', redirect:'error',
      headers:{ authorization, 'content-type':'application/json',
        'x-argo-ai-consent':req.headers.get('x-argo-ai-consent') ?? '' },
    })
    return new Response(upstream.body, {status:upstream.status, headers:{
      'content-type':upstream.headers.get('content-type') ?? 'application/json',
      'cache-control':'no-store',
    }})
  } catch { return new Response(null,{status:503}) }
}
