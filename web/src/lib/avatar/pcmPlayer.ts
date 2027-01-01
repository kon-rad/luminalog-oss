/**
 * Gapless sequential Web Audio player for 24 kHz 16-bit signed little-endian
 * mono PCM returned by `/api/ai/voice-speech` (hosted open-source Kokoro TTS).
 * Exposes a live AnalyserNode so the talking-head renderer lip-syncs directly
 * to the actual spoken waveform.
 */

export const DEFAULT_PCM_SAMPLE_RATE = 24_000

/** Converts raw signed 16-bit little-endian PCM bytes into normalized [-1, 1] floats. */
export function decodePcm16Le(buffer: ArrayBuffer): Float32Array {
  const sampleCount = Math.floor(buffer.byteLength / 2)
  const samples = new Float32Array(sampleCount)
  if (sampleCount === 0) return samples
  const view = new DataView(buffer)
  for (let i = 0; i < sampleCount; i++) {
    samples[i] = view.getInt16(i * 2, true) / 32_768
  }
  return samples
}

export interface PcmClip {
  buffer: ArrayBuffer
  sampleRate: number
}

interface QueuedClip {
  generation: number
  promise: Promise<PcmClip | null>
}

export class PcmAudioQueue {
  private ctx: AudioContext | null = null
  private gain: GainNode | null = null
  private analyser: AnalyserNode | null = null
  private muted = false
  private generation = 0
  private queue: QueuedClip[] = []
  private draining = false
  private activeSources = new Set<AudioBufferSourceNode>()
  private nextStartTime = 0
  private onSpeakingChange?: (speaking: boolean) => void
  private speaking = false

  prepareVideo?: (clip:PcmClip)=>Promise<((clock:AudioContext,start:number,duration:number)=>void)|undefined>

  constructor(opts?: { onSpeakingChange?: (speaking: boolean) => void }) {
    this.onSpeakingChange = opts?.onSpeakingChange
  }

  private ensureContext(): AudioContext | null {
    if (typeof window === 'undefined') return null
    if (!this.ctx) {
      const Ctor = window.AudioContext ?? (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext
      if (!Ctor) return null
      this.ctx = new Ctor()
      this.gain = this.ctx.createGain()
      this.gain.gain.value = this.muted ? 0 : 1
      this.analyser = this.ctx.createAnalyser()
      this.analyser.fftSize = 512
      this.analyser.smoothingTimeConstant = 0.35
      this.analyser.connect(this.gain)
      this.gain.connect(this.ctx.destination)
    }
    if (this.ctx.state === 'suspended') {
      void this.ctx.resume().catch(() => {})
    }
    return this.ctx
  }

  /** Call from a user gesture (e.g. Tap to speak) so browsers unlock Web Audio. */
  unlock(): void {
    this.ensureContext()
  }

  getAnalyser(): AnalyserNode | null {
    return this.analyser
  }

  getSampleRate(): number {
    return this.ctx?.sampleRate ?? DEFAULT_PCM_SAMPLE_RATE
  }

  isPlaying(): boolean {
    return this.speaking
  }

  setMuted(muted: boolean): void {
    this.muted = muted
    if (this.gain && this.ctx) {
      this.gain.gain.setTargetAtTime(muted ? 0 : 1, this.ctx.currentTime, 0.02)
    }
  }

  /** Enqueues a clip promise to play strictly in order once resolved. */
  enqueue(clipPromise: Promise<PcmClip | null>): void {
    const generation = this.generation
    this.queue.push({ generation, promise: clipPromise })
    if (!this.draining) void this.drain()
  }

  /** Immediately interrupts playback and discards all queued clips (barge-in). */
  stop(): void {
    this.generation++
    this.queue = []
    this.nextStartTime = 0
    for (const source of this.activeSources) {
      try {
        source.onended = null
        source.stop()
        source.disconnect()
      } catch {
        // Already stopped.
      }
    }
    this.activeSources.clear()
    this.setSpeaking(false)
  }

  dispose(): void {
    this.stop()
    if (this.ctx) {
      void this.ctx.close().catch(() => {})
      this.ctx = null
      this.gain = null
      this.analyser = null
    }
  }

  private setSpeaking(next: boolean): void {
    if (this.speaking === next) return
    this.speaking = next
    this.onSpeakingChange?.(next)
  }

  private async drain(): Promise<void> {
    this.draining = true
    try {
      while (this.queue.length > 0) {
        const item = this.queue.shift()!
        let clip: PcmClip | null = null
        try {
          clip = await item.promise
        } catch {
          clip = null
        }
        if (item.generation !== this.generation || !clip) continue
        const samples = decodePcm16Le(clip.buffer)
        if (samples.length === 0) continue
        const ctx = this.ensureContext()
        if (!ctx || !this.analyser) continue
        const playVideo = this.prepareVideo && !this.muted ? await this.prepareVideo(clip) : undefined
        if (item.generation !== this.generation) continue
        const audioBuffer = ctx.createBuffer(1, samples.length, clip.sampleRate || DEFAULT_PCM_SAMPLE_RATE)
        audioBuffer.copyToChannel(samples as Float32Array<ArrayBuffer>, 0)
        const source = ctx.createBufferSource()
        source.buffer = audioBuffer
        source.connect(this.analyser)
        const now = ctx.currentTime
        const startAt = Math.max(now + 0.015, this.nextStartTime)
        this.nextStartTime = startAt + audioBuffer.duration
        this.activeSources.add(source)
        this.setSpeaking(true)
        source.onended = () => {
          source.disconnect()
          this.activeSources.delete(source)
          if (this.activeSources.size === 0 && this.queue.length === 0) {
            this.nextStartTime = 0
            this.setSpeaking(false)
          }
        }
        source.start(startAt)
        playVideo?.(ctx,startAt,audioBuffer.duration)
      }
    } finally {
      this.draining = false
      if (this.activeSources.size === 0 && this.queue.length === 0) {
        this.setSpeaking(false)
      }
    }
  }
}
