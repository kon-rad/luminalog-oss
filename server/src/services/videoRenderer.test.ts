import {afterEach,it,expect,vi} from 'vitest'
import {renderFrames} from './videoRenderer'

afterEach(()=>{vi.unstubAllGlobals()})
it('publishes only assistant PCM, acknowledges the viewer and closes the private session',async()=>{
  const calls=vi.fn(async()=>Response.json({id:'worker',publisher_token:'publish',token:'view'}))
  vi.stubGlobal('fetch',calls)
  const sent:any[]=[]
  const peers=new Map<string,Socket>()
  class Socket {
    onopen!:()=>void
    onmessage!:(msg:{data:string})=>void
    close=vi.fn()
    constructor(public path:string) {
      peers.set(path.split('/').pop()!,this)
      queueMicrotask(()=>this.onopen())
    }
    emit(data:object) {queueMicrotask(()=>this.onmessage({data:JSON.stringify(data)}))}
    send(raw:string) {
      const event=JSON.parse(raw)
      sent.push(event)
      if(event.token==='view') this.emit({type:'connected'})
      if(event.type==='ready') peers.get('audio')!.emit({type:'viewer_ready'})
      if(event.type==='end_turn') peers.get('playback')!.emit({type:'media',epoch:0,samples:1920,image:'/9j/AQ=='})
      if(event.type==='played') peers.get('audio')!.emit({type:'ack',id:'end'})
    }
  }
  vi.stubGlobal('WebSocket',Socket)
  const frames=await renderFrames('https://example.invalid',Buffer.alloc(1),Buffer.alloc(1920),AbortSignal.timeout(1000))
  expect(frames).toEqual(['/9j/AQ=='])
  expect(sent.find(e=>e.type==='audio').format.sample_rate).toBe(24000)
  expect(calls).toHaveBeenLastCalledWith('https://example.invalid/v1/sessions/worker',
    expect.objectContaining({method:'DELETE',headers:{authorization:'Bearer publish'}}))
  for(const peer of peers.values()) expect(peer.close).toHaveBeenCalled()
})
