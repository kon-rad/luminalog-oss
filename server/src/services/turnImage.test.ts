import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { _setVaultCatalogForTests } from './vault/accountBackend'
import { vaultStoreWith } from './vault/vaultFixture'
import sharp from 'sharp'
import { EventEmitter } from 'node:events'
import { imageHandler } from './turnImage'
import { finishImage, reserveImage } from './credits/ledger'

vi.mock('../config',()=>({config:{VENICE_AI_API_KEY:'synthetic'}}))
vi.mock('../middleware/requirePro',()=>({resolveEntitlement:async()=>({})}))

vi.mock('../personas/turn',()=>({loadAvailablePersona:async()=>({id:'test',images:['https://augmi-ai-gen.s3.us-east-1.amazonaws.com/personas/test/1.jpg']})}))
vi.mock('./credits/ledger',()=>({mode:()=> 'live',wallet:vi.fn(),reserveImage:vi.fn(),finishImage:vi.fn()}))
const scope = {chatId:'companion-12345678-1234-4234-8234-123456789abc',personaId:'test'}
const body = {...scope,tool:'generate_image',prompt:'Two friends on a walk',operation:scope.chatId.slice(10),confirmed:true,credits:3.5}
let first:Buffer,second:Buffer
let privacy:string,limit:number,providerError:boolean
const mock = vi.fn(async(url:string,init:any)=>{
  if (url.includes('amazonaws.com')) return new Response(new Uint8Array(first))
  if (url.includes('/models?')) {
    const edit = url.endsWith('inpaint')
    return Response.json({data:[{type:edit?'inpaint':'image',id:edit?'firered-image-edit':'z-image-turbo',
      model_spec:{privacy,constraints:{combineImages:true,maxInputImages:limit},pricing:{generation:{usd:0.01},inpaint:{usd:0.04}}}}]})
  }
  if (providerError) return new Response('private diagnostic',{status:500})
  return new Response(new Uint8Array(first))
})
async function run(payload:unknown,uid='owner') {
  const res = Object.assign(new EventEmitter(),{statusCode:200,sendStatus(n:number){this.statusCode=n},
    set:vi.fn(),status(n:number){this.statusCode=n;return this},json:vi.fn()})
  await imageHandler({uid,body:payload} as any,res as any)
  return res
}
beforeEach(async()=>{
  const store=await vaultStoreWith('owner',[{itemId:scope.chatId}])
  _setVaultCatalogForTests(()=>store)
  vi.clearAllMocks()
  vi.stubGlobal('fetch',mock)
  vi.mocked(reserveImage).mockResolvedValue({state:'reserved',id:'00000000-0000-4000-8000-000000000001'})
  vi.mocked(finishImage).mockResolvedValue(true)
  privacy='private'; limit=3; providerError=false
  const fixture=(background:string)=>sharp({create:{width:100,height:100,channels:3,background}}).withMetadata().jpeg().toBuffer()
  first=await fixture('red'); second=await fixture('blue')
})
afterEach(()=>{_setVaultCatalogForTests();vi.unstubAllGlobals();vi.restoreAllMocks()})
it('rejects cancellation, arbitrary links, invalid images and cross-account access before generation',async()=>{
  expect((await run({...body,confirmed:false})).statusCode).toBe(400)
  expect((await run({...body,photo:'https://example.org'})).statusCode).toBe(400)
  expect((await run({...body,photo:'AAAA'})).statusCode).toBe(422)
  expect((await run(body,'other')).statusCode).toBe(403)
  expect(mock).not.toHaveBeenCalled()
  expect(reserveImage).not.toHaveBeenCalled()
})
it.each(['none','gallery','photo','both'])('calls the expected endpoint for %s and strips metadata',async kind=>{
  const portrait = kind==='gallery'||kind==='both'
  const photo = kind==='photo'||kind==='both'
  const count = Number(portrait)+Number(photo)
  const preview = portrait ? (await run({...scope,tool:'preview',index:0})).json.mock.calls[0][0] : null
  expect(reserveImage).not.toHaveBeenCalled()
  const res = await run({...body,credits:count?14:3.5,portrait:portrait?{index:0,digest:preview.digest}:undefined,
    photo:photo?second.toString('base64'):undefined})
  expect(res.statusCode).toBe(200)
  const [url,init] = mock.mock.calls.at(-1)!
  expect(url).toMatch('/image/'+['generate','edit','multi-edit'][count])
  const sent=JSON.parse(init.body)
  if (count===2) expect(new Set(sent.images).size).toBe(2)
  for (const b of [...(sent.images??(sent.image?[sent.image]:[])),res.json.mock.calls[0][0].image]) {
    expect((await sharp(Buffer.from(b,'base64')).metadata()).exif).toBeUndefined()
  }
  expect(finishImage).toHaveBeenCalledTimes(1)
})
it('rejects privacy and capability drift before transmitting media', async()=>{
  privacy='anonymized'
  expect((await run(body)).statusCode).toBe(503)
  privacy='private';limit=1
  const preview=(await run({...scope,tool:'preview',index:0})).json.mock.calls[0][0]
  expect((await run({...body,credits:14,portrait:{index:0,digest:preview.digest},photo:second.toString('base64')})).statusCode).toBe(503)
  expect(reserveImage).not.toHaveBeenCalled()
})
it('releases a failed operation without echoing provider data or logging payloads',async()=>{
  const errors=vi.spyOn(console,'error')
  providerError=true
  const res=await run(body)
  expect(res.statusCode).toBe(503)
  expect(res.json).not.toHaveBeenCalled()
  expect(errors).not.toHaveBeenCalled()
  expect(finishImage).toHaveBeenCalledWith('owner','00000000-0000-4000-8000-000000000001')
})

it('quotes all four selections without a prompt, photo or hold',async()=>{
  for (const inputs of [0,1,2]) {
    const res=await run({...scope,tool:'quote',inputs})
    expect(res.json).toHaveBeenCalledWith({credits:inputs?14:3.5})
  }
  expect(reserveImage).not.toHaveBeenCalled()
  expect(mock.mock.calls.every(([url])=>url.includes('/models?'))).toBe(true)
})

it('keeps explicit web search on the search endpoint',async()=>{
  const {runTurnTools}=await import('./turnSearch.js')
  mock.mockResolvedValueOnce(Response.json({results:[{title:'Weather',url:'https://example.org',content:'clear'}]}))
  const query='Kyoto weather'
  const message='search the web for '+query
  const messages=[{role:'system',content:''},{role:'user',content:message}]
  const progress=vi.fn()
  await runTurnTools(messages,message,query,true,'chat',progress,()=>false,
    {name:'venice',apiKey:'synthetic',baseUrl:'https://example.org',chatModel:'test',embeddingModel:'test'})
  expect(mock.mock.calls[0][0]).toBe('https://example.org/augment/search')
  expect(messages[1].content).toContain('clear')
  expect(reserveImage).not.toHaveBeenCalled()
})

it('blocks a changed gallery preview and stale price before reserving',async()=>{
  expect((await run({...body,portrait:{index:0,digest:'0'.repeat(64)},credits:14})).statusCode).toBe(412)
  expect((await run({...body,credits:1})).statusCode).toBe(412)
  expect(reserveImage).not.toHaveBeenCalled()
})
it('refuses insufficient balance and retried operations before invoking Venice inference',async()=>{
  for (const state of ['insufficient','pending','paid','failed']) {
    vi.mocked(reserveImage).mockResolvedValueOnce({state})
    expect((await run(body)).statusCode).toBe(state==='insufficient'?402:409)
  }
  expect(mock.mock.calls.every(([url])=>url.includes('/models?'))).toBe(true)
  expect(finishImage).not.toHaveBeenCalled()
})
