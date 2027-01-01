import { afterEach, expect, it, vi } from 'vitest'
import { PremiumVideo, clipCost } from './premium'
vi.mock('@/lib/firebase',()=>({auth:{currentUser:{uid:'owner',getIdToken:async()=>'fake'}}}))
const clip={sampleRate:24000,buffer:new ArrayBuffer(48000)}
function setup(accept=true) {
  const update=vi.fn(),display=vi.fn()
  const video=new PremiumVideo('test',update,display)
  const post=vi.fn(async (_url:string,options:RequestInit)=>{
    const body=JSON.parse(String(options.body))
    return Response.json(body.action==='quote'?{creditsPerMinute:12}:{credits:0.2,frames:['/9j/']})
  })
  vi.stubGlobal('window',{confirm:()=>accept})
  vi.stubGlobal('fetch',post)
  vi.stubGlobal('requestAnimationFrame',()=>1)
  vi.stubGlobal('cancelAnimationFrame',vi.fn())
  return {video,post,update,display}
}
afterEach(()=>{vi.unstubAllGlobals()})
it('keeps Standard local before and after declining the quote',async()=>{
  const {video,post}=setup(false)
  await video.prepare(clip)
  expect(post).not.toHaveBeenCalled()
  await video.enable()
  await video.prepare(clip)
  expect(post).toHaveBeenCalledTimes(1)
  expect(JSON.parse(String(post.mock.calls[0][1].body))).toEqual({action:'quote',personaId:'test'})
})
it('plays approved frames against the audio clock and drops stale callbacks',async()=>{
  const {video,post,display}=setup()
  await video.enable()
  const play=await video.prepare(clip)
  expect(JSON.parse(String(post.mock.calls[1][1].body))).toMatchObject({action:'render',confirmed:true,creditsPerMinute:12})
  play?.({currentTime:1} as AudioContext,1,1)
  expect(display).toHaveBeenLastCalledWith('/9j/')
  video.interrupt()
  play?.({currentTime:1} as AudioContext,1,1)
  expect(display).toHaveBeenLastCalledWith(null)
  expect(clipCost(48000,12)).toEqual(0.2)
})
it('falls back without requesting more renders after credit denial',async()=>{
  const {video,post,update}=setup()
  await video.enable()
  post.mockResolvedValueOnce(new Response(null,{status:402}))
  await video.prepare(clip)
  await video.prepare(clip)
  expect(post).toHaveBeenCalledTimes(2)
  expect(update).toHaveBeenLastCalledWith(expect.stringContaining('Insufficient'),false)
})
it('stops submitting speech at the confirmed cap and requires a new activation',async()=>{
  const {video,post,update}=setup()
  await video.enable()
  for(let n=0;n<61;n++) await video.prepare(clip)
  expect(post).toHaveBeenCalledTimes(61) // one quote, sixty seconds
  expect(update).toHaveBeenLastCalledWith(expect.stringContaining('limit'),false)
})
