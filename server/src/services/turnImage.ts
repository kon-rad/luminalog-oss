import sharp from 'sharp'
import { createHash } from 'node:crypto'
import { z } from 'zod'
import { config } from '../config'
import { imageGallery } from '../personas/companions'
import { loadAvailablePersona } from '../personas/turn'
import { permitsHostedConversation } from './hostedConversation'
import { chargeMicroUsdForCost, creditsFromMicroUsd, IMAGE_USD_PER_CALL } from './credits/catalog'
import { finishImage, imageStatus, mode, reserveImage, wallet } from './credits/ledger'
import { resolveEntitlement } from '../middleware/requirePro'
import type { Request, Response } from 'express'

const base = 'https://api.venice.ai/api/v1'
const scope = z.object({
  chatId: z.string().regex(/^companion-[a-f0-9-]{36}$/),
  personaId: z.string().regex(/^[a-z0-9-]{1,80}$/),
})
const request = z.discriminatedUnion('tool', [
  scope.extend({tool:z.literal('status'), operation:z.string().uuid()}).strict(),
  scope.extend({tool:z.literal('quote'), inputs:z.number().int().min(0).max(2)}).strict(),
  scope.extend({tool:z.literal('preview'), index:z.number().int().min(0).max(19)}).strict(),
  scope.extend({
    tool:z.literal('generate_image'), confirmed:z.literal(true), operation:z.string().uuid(),
    prompt:z.string().trim().min(1).max(1200), credits:z.number().positive(),
    portrait:z.object({index:z.number().int().min(0).max(19), digest:z.string().regex(/^[a-f0-9]{64}$/)}).strict().optional(),
    photo:z.string().min(4).max(2800000).regex(/^[A-Za-z0-9+/]+={0,2}$/).optional(),
  }).strict(),
])

async function bytes(response:ResponseLike) {
  if (!response.ok || !response.body) {
    await response.body?.cancel()
    throw new Error('Unavailable')
  }
  const chunks:Buffer[] = []
  let size = 0
  const reader = response.body.getReader()
  for (;;) {
    const {done,value} = await reader.read()
    if (done) break
    if ((size += value.length)>8*1024*1024) {
      await reader.cancel()
      throw new Error('Too large')
    }
    chunks.push(Buffer.from(value))
  }
  return Buffer.concat(chunks)
}
type ResponseLike = Awaited<ReturnType<typeof fetch>>

export async function cleanImage(data:Buffer) {
  if (!(data[0]===255 && data[1]===216) && !data.subarray(0,8).equals(Buffer.from('89504e470d0a1a0a','hex'))) throw new Error('Format')
  const image = sharp(data,{limitInputPixels:12000000,failOn:'warning'})
  const meta = await image.metadata()
  if ((meta.pages??1)!==1 || Math.min(meta.width,meta.height)<64 || Math.max(meta.width,meta.height)>4096) throw new Error('Dimensions')
  return image.rotate().resize(1280,1280,{fit:'inside',withoutEnlargement:true}).jpeg({quality:90}).toBuffer()
}

export async function imageModel(inputs:number) {
  const type = inputs ? 'inpaint' : 'image'
  const model = inputs ? 'firered-image-edit' : 'z-image-turbo'
  const usd = IMAGE_USD_PER_CALL[model].baseUsd
  const catalog = await fetch(base+'/models?type='+type,{redirect:'error',signal:AbortSignal.timeout(5000)})
  if (!catalog.ok) throw new Error('Catalog')
  const spec = (await catalog.json() as any).data.find((m:any)=>m.id===model && m.type===type)?.model_spec
  const limits = spec?.constraints
  if (spec?.offline===true || spec?.privacy!=='private' || spec.pricing?.[inputs?'inpaint':'generation']?.usd!==usd ||
      spec.pricing.inputImages || (inputs && (limits?.combineImages!==true ||
      !Number.isInteger(limits.maxInputImages??3) || (limits.maxInputImages??3)<inputs))) throw new Error('Unsupported')
  return {model,usd,inputs,credits:creditsFromMicroUsd(chargeMicroUsdForCost(usd))}
}

export async function imageHandler(req:Request,res:Response) {
  res.set('Cache-Control','no-store')
  const parsed = request.safeParse(req.body)
  if (!parsed.success) return void res.sendStatus(400)
  const data = parsed.data
  const uid = (req as any).uid as string
  let hold:string|undefined
  try {
    if (!uid || !await permitsHostedConversation(uid,data.chatId)) return void res.sendStatus(403)
    if (data.tool==='status') return void res.json({state:await imageStatus(uid,data.operation)})
    const persona = await loadAvailablePersona(data.personaId)
    if (!persona) return void res.sendStatus(403)
    if (mode()!=='live' || !config.VENICE_AI_API_KEY) return void res.sendStatus(503)
    if (data.tool==='quote') {
      const {credits} = await imageModel(data.inputs)
      return void res.json({credits})
    }
    const refs:string[] = []
    const index = data.tool==='preview' ? data.index : data.portrait?.index
    if (index!==undefined) {
      const gallery = imageGallery(persona)
      const url = gallery[index]
      if (!url) return void res.sendStatus(422)
      const photo = await cleanImage(await bytes(await fetch(url,{redirect:'error',signal:AbortSignal.timeout(8000)})))
      const digest = createHash('sha256').update(photo).digest('hex')
      if (data.tool==='preview') return void res.json({digest,image:photo.toString('base64'),count:gallery.length})
      if (data.portrait?.digest!==digest) return void res.sendStatus(412)
      refs.push(photo.toString('base64'))
    }
    if (data.tool!=='generate_image') return void res.sendStatus(400)
    if (data.photo) {
      try { refs.push((await cleanImage(Buffer.from(data.photo,'base64'))).toString('base64')) }
      catch { return void res.sendStatus(422) }
    }
    const rate = await imageModel(refs.length)
    if (data.credits!==rate.credits) return void res.sendStatus(412)
    const receipt = await resolveEntitlement(uid,undefined,undefined,true)
    await wallet(uid,receipt.period)
    if (res.destroyed) return
    const reservation = await reserveImage(uid,data.operation,rate.credits)
    if (!reservation.id) return void res.status(reservation.state==='insufficient'?402:409).json({state:reservation.state})
    hold = reservation.id
    const prompt = refs.length===2 ? 'Show both distinct people together in one scene, one from each image. '+data.prompt : data.prompt
    const endpoint = ['generate','edit','multi-edit'][refs.length]
    const body = refs.length ? {modelId:rate.model,prompt,output_format:'jpeg',
      ...(refs.length===1 ? {image:refs[0]} : {images:refs})} :
      {model:rate.model,prompt,format:'jpeg',width:1024,height:1024,return_binary:true}
    const abort = new AbortController()
    res.once('close',()=>abort.abort())
    if (res.destroyed) throw new Error('Disconnected')
    const response = await fetch(base+'/image/'+endpoint,{method:'POST',redirect:'error',
      signal:AbortSignal.any([abort.signal,AbortSignal.timeout(85000)]),
      headers:{Authorization:'Bearer '+config.VENICE_AI_API_KEY,'Content-Type':'application/json'},body:JSON.stringify(body)})
    const image = await cleanImage(await bytes(response))
    if (res.destroyed || !await permitsHostedConversation(uid,data.chatId)) throw new Error('Unavailable')
    if (!await finishImage(uid,hold,rate)) throw new Error('Expired')
    hold = undefined
    res.json({image:image.toString('base64'),model:rate.model})
  } catch {
    if (hold) await finishImage(uid,hold).catch(()=>{}) // expiry releases crash leftovers
    if (!res.destroyed && !res.headersSent) res.sendStatus(503)
  }
}
