// Private OpenSpline Lite endpoint. Neither a worker token nor its URL reaches clients.
// Collect one short phrase before local playback so the original audio remains the only clock.
export async function renderFrames(base:string, portrait:Buffer, pcm:Buffer, signal:AbortSignal) {
  const form = new FormData()
  form.set('portrait',new Blob([new Uint8Array(portrait)],{type:'image/jpeg'}),'portrait.jpg')
  form.set('quality','low')
  const endpoint = base + '/v1/sessions'
  const response = await fetch(endpoint,{method:'POST',body:form,signal,redirect:'error'})
  if (!response.ok) throw Error('No capacity')
  const session = await response.json() as {id:string;token:string;publisher_token:string}
  if (!/^[a-zA-Z0-9_-]{1,128}$/.test(session.id) || !session.publisher_token || !session.token) throw Error('No session')
  const resource = endpoint+'/'+session.id
  const sockets:WebSocket[] = []
  try {
    signal.throwIfAborted()
    return await new Promise<string[]>((resolve,reject)=>{
      const fail = () => reject(Error('Incomplete render'))
      signal.addEventListener('abort',fail,{once:true})
      const frames:string[] = []
      let sent=false, size=0
      function connect(path:string,token:string,receive:(event:any)=>void) {
        const ws = new WebSocket(resource.replace(/^http/,'ws')+'/'+path)
        sockets.push(ws)
        ws.onopen=()=>ws.send(JSON.stringify({token}))
        ws.onerror=ws.onclose=fail
        ws.onmessage=event=>{
          try {
            const data=JSON.parse(String(event.data))
            if (data.type==='error' || data.discarded) return fail()
            receive(data)
          } catch { fail() }
        }
        return (value:object)=>ws.send(JSON.stringify(value))
      }
      const publish=connect('audio',session.publisher_token,event=>{
        if (event.type==='ack' && event.id==='end') {
          if (frames.length < Math.ceil(pcm.length/48000*20)) return fail()
          resolve(frames)
        }
        if (sent || !(event.type==='viewer_ready'||(event.type==='ready'&&event.viewer_ready))) return
        sent=true
        for(let i=0;i<pcm.length;i+=4800) {
          publish({type:'audio',id:String(i),data:pcm.subarray(i,i+4800).toString('base64'),
            format:{sample_rate:24000,channels:1,encoding:'pcm_s16le'}})
        }
        publish({type:'end_turn',id:'end',drain:true})
      })
      const playback=connect('playback',session.token,event=>{
        const {type,image,samples,epoch,sequence}=event
        if(type==='connected') playback({type:'ready'})
        if(type==='idle') playback({type:'idle_played',epoch,sequence})
        if(type==='media') {
          if(typeof image!=='string'||!image.startsWith('/9j/')||image.length>300000||
            (size+=image.length)>12000000||frames.length>=320) return fail()
          frames.push(image)
          playback({type:'played',epoch,samples})
        }
      })
    })
  } finally {
    for(const socket of sockets) socket.close()
    await fetch(resource,{method:'DELETE',headers:{authorization:'Bearer '+session.publisher_token},
      redirect:'error',signal:AbortSignal.timeout(1500)}).catch(()=>{})
  }
}
