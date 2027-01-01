import { auth } from '@/lib/firebase'
import type { PcmClip } from './pcmPlayer'

export function clipCost(bytes:number, rate:number) {
  // 24 kHz mono PCM16, charged in thousandths of a credit per completed phrase.
  return Math.ceil(bytes * rate / 2880) / 1000
}

export class PremiumVideo {
  private controller = new AbortController()
  private rate = 0
  private spent = 0
  private animations = new Set<number>()
  private checking = false
  private uid = auth.currentUser?.uid
  constructor(private personaId:string, private update:(text:string,active:boolean)=>void,
    private display:(jpeg:string|null)=>void) {}

  private async post(data:object) {
    const signal = this.controller.signal
    const user = auth.currentUser
    if (!user || user.uid !== this.uid) throw Error()
    const token = await user.getIdToken()
    if (auth.currentUser?.uid !== this.uid) throw Error()
    const response = await fetch('/api/ai/persona-video',{
      method:'POST', cache:'no-store', signal:AbortSignal.any([signal,AbortSignal.timeout(20000)]),
      headers:{authorization:'Bearer '+token,'content-type':'application/json'},
      body:JSON.stringify({personaId:this.personaId,...data}),
    })
    if (!response.ok) throw Error(String(response.status))
    const result = await response.json()
    signal.throwIfAborted()
    if (auth.currentUser?.uid !== this.uid) throw Error()
    return result
  }

  async enable() {
    const signal = this.controller.signal
    this.checking = true
    this.update('Checking Premium availability…',false)
    try {
      const {creditsPerMinute:rate} = await this.post({action:'quote'})
      if (!Number.isSafeInteger(rate) || rate <= 0) throw Error()
      if (!window.confirm('Premium sends the approved portrait and spoken AI replies, which may contain journal details, to the video renderer. '+rate+' credits per minute of rendered speech, rounded up to 0.001 per phrase. Limit '+rate+' credits for this activation. Voice and AI usage are separate. Continue?')) {
        this.update('',false)
        return
      }
      this.rate=rate
      this.spent=0
      this.update('Premium · up to '+rate+' credits',true)
    } catch {
      if (!signal.aborted) this.update('Premium unavailable. Standard video is active.',false)
    } finally {this.checking=false}
  }

  interrupt() {
    this.controller.abort()
    this.controller=new AbortController()
    if(this.checking) this.update('',false)
    for(const id of this.animations) cancelAnimationFrame(id)
    this.animations.clear()
    this.display(null)
  }

  disable(message='') {
    this.rate=0
    this.interrupt()
    this.update(message,false)
  }

  async prepare(clip:PcmClip) {
    if (!this.rate) return
    if (typeof document !== 'undefined' && document.hidden) { this.disable(); return }
    const bytes = new Uint8Array(clip.buffer)
    const cost=clipCost(bytes.length,this.rate)
    if (cost+this.spent>this.rate || bytes.length>576000 || clip.sampleRate!==24000) {
      this.disable('Premium limit reached or phrase too long. Standard video is active.')
      return
    }
    const signal=this.controller.signal
    try {
      let binary=''
      for(let i=0;i<bytes.length;i+=8192) binary+=String.fromCharCode(...bytes.subarray(i,i+8192))
      // Reserve locally before dispatch. A lost response must not reopen the spending cap.
      this.spent=Math.round((this.spent+cost)*1000)/1000
      const {frames,credits}=await this.post({action:'render',confirmed:true,operation:crypto.randomUUID(),
        creditsPerMinute:this.rate,pcm:btoa(binary)})
      if (!Array.isArray(frames)||!frames.length||credits!==cost) throw Error()
      this.update('Premium · '+(this.rate-this.spent).toFixed(3)+' credits left in limit',true)
      return (clock:AudioContext,start:number,duration:number)=>{
        let index=-1, id=0
        const draw=()=>{
          this.animations.delete(id)
          if(signal.aborted) return
          const elapsed=clock.currentTime-start
          if(elapsed>=duration) {this.display(null);return}
          const next=Math.floor(elapsed*frames.length/duration)
          if(next>=0 && next!==index) {index=next;this.display(frames[index])}
          id=requestAnimationFrame(draw)
          this.animations.add(id)
        }
        draw()
      }
    } catch (error) {
      if(!signal.aborted) this.disable(error instanceof Error && error.message==='402'
        ? 'Insufficient credits. Standard video is active.' : 'Premium interrupted. Standard video is active.')
    }
  }
}
