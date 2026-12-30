'use client'

import { useEffect, useRef, useState } from 'react'
import { Loader2 } from 'lucide-react'
import {
  BlinkController,
  detectPortraitRig,
  renderTalkingHeadFrame,
  type PortraitRig,
} from './faceRig'
import {
  extractFormantTargets,
  SILENT_VISEME,
  syntheticVisemeAt,
  VisemeSmoother,
} from './visemeAnalyzer'
import { fetchPortraitObjectUrl } from './voiceSpeechClient'

export interface TalkingHeadCanvasProps {
  personaName: string
  portraitUrl?: string
  callState: 'idle' | 'listening' | 'thinking' | 'speaking'
  /** Live Web Audio analyser when playing hosted Kokoro PCM speech. */
  getAnalyser: () => AnalyserNode | null
  getSampleRate: () => number
  /** True when speaking via browser speechSynthesis fallback (synthetic envelope). */
  syntheticSpeaking: boolean
  onRigStatusChange?: (status: 'loading' | 'rigged' | 'ambient') => void
}

function initialsOf(name: string): string {
  const parts = name.trim().split(/\s+/).filter(Boolean)
  if (parts.length === 0) return 'A'
  if (parts.length === 1) return parts[0].slice(0, 2).toUpperCase()
  return (parts[0][0] + parts[parts.length - 1][0]).toUpperCase()
}

export default function TalkingHeadCanvas({
  personaName,
  portraitUrl,
  callState,
  getAnalyser,
  getSampleRate,
  syntheticSpeaking,
  onRigStatusChange,
}: TalkingHeadCanvasProps) {
  const canvasRef = useRef<HTMLCanvasElement | null>(null)
  const imageRef = useRef<HTMLImageElement | null>(null)
  const rigRef = useRef<PortraitRig | null>(null)
  const callStateRef = useRef(callState)
  const syntheticRef = useRef(syntheticSpeaking)
  const [imageReady, setImageReady] = useState(false)
  const [loading, setLoading] = useState(!!portraitUrl)
  const [energyLevel, setEnergyLevel] = useState(0)

  callStateRef.current = callState
  syntheticRef.current = syntheticSpeaking

  // Load portrait through our authenticated same-origin proxy (CORS-clean for Canvas/MediaPipe)
  // and build the 478-landmark face rig once per portrait.
  useEffect(() => {
    let active = true
    let objectUrl: string | null = null
    const controller = new AbortController()
    imageRef.current = null
    rigRef.current = null
    setImageReady(false)

    if (!portraitUrl) {
      setLoading(false)
      onRigStatusChange?.('ambient')
      return () => controller.abort()
    }

    setLoading(true)
    onRigStatusChange?.('loading')

    ;(async () => {
      try {
        objectUrl = await fetchPortraitObjectUrl(portraitUrl, controller.signal)
        if (!active) return
        if (!objectUrl) {
          setLoading(false)
          onRigStatusChange?.('ambient')
          return
        }
        const img = new Image()
        img.decoding = 'async'
        await new Promise<void>((resolve, reject) => {
          img.onload = () => resolve()
          img.onerror = () => reject(new Error('Image load failed'))
          img.src = objectUrl!
        })
        if (!active) return
        imageRef.current = img
        setImageReady(true)
        setLoading(false)

        const rig = await detectPortraitRig(img)
        if (!active) return
        rigRef.current = rig
        onRigStatusChange?.(rig ? 'rigged' : 'ambient')
      } catch {
        if (active) {
          setLoading(false)
          onRigStatusChange?.('ambient')
        }
      }
    })()

    return () => {
      active = false
      controller.abort()
      if (objectUrl) URL.revokeObjectURL(objectUrl)
    }
  }, [portraitUrl, onRigStatusChange])

  // 60 FPS animation loop driven by real Web Audio FFT formants (or synthetic envelope fallback).
  useEffect(() => {
    const canvas = canvasRef.current
    if (!canvas) return
    const ctx = canvas.getContext('2d')
    if (!ctx) return

    const smoother = new VisemeSmoother()
    const blinker = new BlinkController()
    let bins = new Uint8Array(256)
    let rafId = 0
    let lastTs = performance.now()
    let lastMeterUpdate = 0
    const startTs = lastTs
    const reducedMotion =
      typeof window !== 'undefined' &&
      typeof window.matchMedia === 'function' &&
      window.matchMedia('(prefers-reduced-motion: reduce)').matches

    const tick = (now: number) => {
      const dt = Math.min(0.1, Math.max(0.001, (now - lastTs) / 1000))
      lastTs = now
      const timeSec = (now - startTs) / 1000

      let target = SILENT_VISEME
      const analyser = getAnalyser()
      if (analyser && callStateRef.current === 'speaking' && !syntheticRef.current) {
        if (bins.length !== analyser.frequencyBinCount) {
          bins = new Uint8Array(analyser.frequencyBinCount)
        }
        analyser.getByteFrequencyData(bins)
        target = extractFormantTargets(bins, getSampleRate(), analyser.fftSize)
      } else if (syntheticRef.current && callStateRef.current === 'speaking') {
        target = syntheticVisemeAt(timeSec, true)
      }

      const viseme = smoother.step(target, dt)
      const blink = blinker.update(timeSec)

      // Update CSS speaking-ring glow at ~15 Hz to avoid React re-render churn.
      if (now - lastMeterUpdate > 66) {
        lastMeterUpdate = now
        setEnergyLevel(Math.round(viseme.energy * 20) / 20)
      }

      const img = imageRef.current
      if (img) {
        const dpr = Math.min(window.devicePixelRatio || 1, 2)
        const rect = canvas.getBoundingClientRect()
        const w = Math.max(1, Math.round(rect.width * dpr))
        const h = Math.max(1, Math.round(rect.height * dpr))
        if (canvas.width !== w || canvas.height !== h) {
          canvas.width = w
          canvas.height = h
        }
        renderTalkingHeadFrame(
          ctx,
          img,
          rigRef.current,
          {
            viseme,
            blink,
            timeSec,
            callState: callStateRef.current,
            reducedMotion,
          },
          w,
          h,
        )
      }

      rafId = window.requestAnimationFrame(tick)
    }

    rafId = window.requestAnimationFrame(tick)
    return () => window.cancelAnimationFrame(rafId)
  }, [getAnalyser, getSampleRate])

  const glowOpacity = callState === 'speaking' ? 0.25 + energyLevel * 0.65 : callState === 'listening' ? 0.35 : 0.08
  const ringColor = callState === 'listening' ? '#34D399' : '#F2CB4C'

  return (
    <div
      className="relative h-full w-full overflow-hidden rounded-lg"
      style={{
        background: 'radial-gradient(circle at 50% 35%, #26211A 0%, #16130E 78%)',
        boxShadow: `inset 0 0 0 1.5px rgba(242, 203, 76, ${glowOpacity.toFixed(2)})`,
      }}
    >
      <canvas
        ref={canvasRef}
        aria-label={`${personaName} live talking avatar`}
        className={`h-full w-full transition-opacity duration-300 ${imageReady ? 'opacity-100' : 'opacity-0'}`}
      />

      {!imageReady && !loading && (
        <div className="absolute inset-0 flex flex-col items-center justify-center gap-3 p-6 text-center">
          <div
            className="serif flex h-28 w-28 items-center justify-center rounded-full text-3xl font-semibold transition-transform duration-150"
            style={{
              background: 'linear-gradient(145deg, #2A231A, #19150F)',
              color: '#F2CB4C',
              border: `2px solid ${ringColor}`,
              transform: `scale(${(1 + energyLevel * 0.08).toFixed(3)})`,
              boxShadow: `0 0 ${Math.round(16 + energyLevel * 32)}px rgba(242, 203, 76, ${glowOpacity.toFixed(2)})`,
            }}
          >
            {initialsOf(personaName)}
          </div>
          <p className="text-xs tracking-wide text-[#D4CBBF]">Voice presence active</p>
        </div>
      )}

      {loading && (
        <div className="absolute inset-0 flex items-center justify-center">
          <Loader2 size={24} className="animate-spin text-[#F2CB4C]" aria-label="Preparing portrait" />
        </div>
      )}

      {/* Subtle audio-reactive rim indicator at the bottom edge of the frame. */}
      <div
        aria-hidden="true"
        className="pointer-events-none absolute inset-x-0 bottom-0 h-1 transition-opacity duration-150"
        style={{
          background: `linear-gradient(90deg, transparent, ${ringColor}, transparent)`,
          opacity: callState === 'speaking' ? Math.max(0.25, energyLevel) : callState === 'listening' ? 0.6 : 0,
        }}
      />
    </div>
  )
}
