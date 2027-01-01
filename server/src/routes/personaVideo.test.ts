import { afterEach,beforeEach,expect,it,vi } from 'vitest'
import { videoHandler } from './personaVideo'
import { reserveVideo,finishVideo } from '../services/credits/ledger'
import { renderFrames } from '../services/videoRenderer'
vi.mock('../middleware/firebaseAuth',()=>({firebaseAuth:vi.fn()}))
vi.mock('../middleware/requireAiConsent',()=>({requireAiConsent:vi.fn()}))
vi.mock('../middleware/requirePro',()=>({resolveEntitlement:async()=>({})}))
vi.mock('../services/credits/ledger',()=>({mode:()=>process.env.ARGO_AI_BILLING,wallet:vi.fn(),reserveVideo:vi.fn(),finishVideo:vi.fn()}))
vi.mock('node:fs/promises',()=>({stat:async()=>({size:10}),readFile:async()=>Buffer.from('test')}))
vi.mock('../personas/turn',()=>({loadAvailablePersona:async()=>({kind:'original'})}))
vi.mock('../services/turnImage',()=>({cleanImage:async(b:Buffer)=>b}))
vi.mock('../services/videoRenderer',()=>({renderFrames:vi.fn()}))
const data={personaId:'sample',action:'render',confirmed:true,operation:crypto.randomUUID(),creditsPerMinute:12,pcm:Buffer.alloc(48000).toString('base64')}
async function send(body:object) {
  const res={set:vi.fn(),once:vi.fn(),sendStatus:vi.fn(),json:vi.fn()}
  await videoHandler({uid:'owner',body} as any,res as any)
  return res
}
beforeEach(()=>{
  vi.stubEnv('ARGO_AI_BILLING','live')
  vi.stubEnv('ARGO_VIDEO_ORIGIN','https://example.invalid')
  vi.stubEnv('ARGO_VIDEO_PORTRAITS','/mock')
  vi.stubEnv('ARGO_VIDEO_CREDITS_PER_MINUTE','12')
  vi.mocked(reserveVideo).mockResolvedValue({state:'reserved',id:'00000000-0000-4000-8000-000000000001'})
  vi.mocked(finishVideo).mockResolvedValue(true)
  vi.mocked(renderFrames).mockResolvedValue(['/9j/'])
})
afterEach(()=>{vi.clearAllMocks();vi.unstubAllEnvs()})
it('does not charge for discovery, stale quotes, missing consent or tracking-only mode',async()=>{
  expect((await send({action:'quote',personaId:'sample'})).json).toHaveBeenCalledWith({creditsPerMinute:12})
  expect((await send({...data,confirmed:false})).sendStatus).toHaveBeenCalledWith(400)
  expect((await send({...data,creditsPerMinute:1})).sendStatus).toHaveBeenCalledWith(412)
  vi.stubEnv('ARGO_AI_BILLING','usage')
  expect((await send(data)).sendStatus).toHaveBeenCalledWith(503)
  expect(reserveVideo).not.toHaveBeenCalled()
})
it('holds the server price and settles completed video only',async()=>{
  expect((await send(data)).json).toHaveBeenCalledWith({frames:['/9j/'],credits:0.2})
  expect(reserveVideo).toHaveBeenCalledWith('owner',data.operation,0.2)
  expect(finishVideo).toHaveBeenCalledWith('owner','00000000-0000-4000-8000-000000000001',1)
})
it('rejects insufficient funds before inference and releases a failed render',async()=>{
  vi.mocked(reserveVideo).mockResolvedValueOnce({state:'insufficient'})
  expect((await send(data)).sendStatus).toHaveBeenCalledWith(402)
  expect(renderFrames).not.toHaveBeenCalled()
  vi.mocked(renderFrames).mockRejectedValueOnce(Error())
  expect((await send(data)).sendStatus).toHaveBeenCalledWith(503)
  expect(finishVideo).toHaveBeenCalledWith('owner','00000000-0000-4000-8000-000000000001')
})
