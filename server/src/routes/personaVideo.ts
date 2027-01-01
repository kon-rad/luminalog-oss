import { Router, type Request, type Response } from 'express'
import { readFile, stat } from 'node:fs/promises'
import { join } from 'node:path'
import { z } from 'zod'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { requireAiConsent } from '../middleware/requireAiConsent'
import { resolveEntitlement } from '../middleware/requirePro'
import { loadAvailablePersona } from '../personas/turn'
import { mode, wallet, reserveVideo, finishVideo } from '../services/credits/ledger'
import { renderFrames } from '../services/videoRenderer'
import { cleanImage } from '../services/turnImage'

const scope = z.object({personaId:z.string().regex(/^[a-z0-9-]{1,80}$/)})
const body = z.discriminatedUnion('action',[
  scope.extend({action:z.literal('quote')}).strict(),
  scope.extend({action:z.literal('render'),confirmed:z.literal(true),operation:z.string().uuid(),
    creditsPerMinute:z.number().positive(),pcm:z.string().min(4).max(768000).regex(/^[A-Za-z0-9+/]+={0,2}$/)}).strict(),
])
const active=new Set<string>()
export async function videoHandler(req:Request,res:Response) {
  res.set('Cache-Control','no-store')
  const uid=(req as Request & {uid:string}).uid
  const input=body.safeParse(req.body)
  if(!uid || !input.success) return void res.sendStatus(400)
  const data=input.data
  const base=process.env.ARGO_VIDEO_ORIGIN
  const directory=process.env.ARGO_VIDEO_PORTRAITS
  const rate=Number(process.env.ARGO_VIDEO_CREDITS_PER_MINUTE)
  // An operator must stage approved portraits. Never fetch an arbitrary user URL.
  if(mode()!=='live'||!base||!/^https:\/\/[a-z0-9.-]+(:\d+)?$/.test(base)||
    !directory||!Number.isSafeInteger(rate)||rate<1||rate>1000||typeof WebSocket==='undefined')
    return void res.sendStatus(503)
  const file=join(directory,data.personaId+'.jpg')
  let hold:string|undefined, acquired=false
  const abort=new AbortController()
  res.once('close',()=>abort.abort())
  try {
    const persona=await loadAvailablePersona(data.personaId)
    if(!persona || !['original','public_domain'].includes(persona.kind) || (await stat(file)).size>5000000) return void res.sendStatus(404)
    if(data.action==='quote') return void res.json({creditsPerMinute:rate})
    if(data.creditsPerMinute!==rate) return void res.sendStatus(412)
    if(active.has(uid)) return void res.sendStatus(429)
    active.add(uid)
    acquired=true
    const pcm=Buffer.from(data.pcm,'base64')
    if(!pcm.length||pcm.length%2||pcm.toString('base64')!==data.pcm) return void res.sendStatus(400)
    const seconds=pcm.length/48000
    const credits=Math.ceil(pcm.length*rate/2880)/1000
    const receipt=await resolveEntitlement(uid,undefined,undefined,true)
    await wallet(uid,receipt.period)
    const result=await reserveVideo(uid,data.operation,credits)
    if(!result.id) return void res.sendStatus(result.state==='insufficient'?402:409)
    hold=result.id
    const portrait=await cleanImage(await readFile(file))
    const signal=AbortSignal.any([abort.signal,AbortSignal.timeout(15000)])
    const frames=await renderFrames(base,portrait,pcm,signal)
    signal.throwIfAborted()
    if(!frames.length || !await finishVideo(uid,hold,seconds)) throw Error('Render unavailable')
    hold=undefined
    res.json({frames,credits})
  } catch {
    if(!res.destroyed && !res.headersSent) res.sendStatus(503)
  } finally {
    if(hold) await finishVideo(uid,hold).catch(()=>{}) // abandoned holds expire automatically
    if(acquired) active.delete(uid)
  }
}
export const personaVideoRouter=Router()
personaVideoRouter.post('/',firebaseAuth,requireAiConsent,videoHandler)
