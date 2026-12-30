/**
 * Real-time audio-to-viseme formant analyzer for browser talking-head animation.
 * Maps Web Audio FFT bins (or a synthetic fallback envelope for browser
 * speechSynthesis) into smooth jaw, lip-width, lip-tension, energy, and vocal
 * emphasis channels suitable for 60 FPS facial mesh deformation.
 */

export interface VisemeFrame {
  /** 0..1 vertical jaw/mouth opening driven mainly by F1 vowel energy. */
  jawOpen: number
  /** -1..1 horizontal lip shape (-1 rounded/puckered "oo", +1 spread "ee/smile"). */
  mouthWidth: number
  /** 0..1 sibilant/fricative lip narrowing ("s", "f", "sh"). */
  lipTension: number
  /** 0..1 overall vocal energy for rim glow and micro-nods. */
  energy: number
  /** 0..1 peak-detected emphasis for subtle eyebrow lifts and head nods. */
  emphasis: number
  /** True when vocal energy crosses the speech activity threshold. */
  speaking: boolean
}

export const SILENT_VISEME: VisemeFrame = {
  jawOpen: 0,
  mouthWidth: 0,
  lipTension: 0,
  energy: 0,
  emphasis: 0,
  speaking: false,
}

function clamp(v: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, v))
}

function bandAverage(bins: Uint8Array, sampleRate: number, fftSize: number, lowHz: number, highHz: number): number {
  const nyquist = sampleRate / 2
  if (nyquist <= 0 || bins.length === 0) return 0
  const binHz = sampleRate / fftSize
  const start = Math.max(0, Math.floor(lowHz / binHz))
  const end = Math.min(bins.length - 1, Math.ceil(highHz / binHz))
  if (end < start) return 0
  let sum = 0
  for (let i = start; i <= end; i++) sum += bins[i]
  return sum / ((end - start + 1) * 255)
}

/** Extracts raw unsmoothed viseme targets from a Web Audio frequency snapshot. */
export function extractFormantTargets(bins: Uint8Array, sampleRate: number, fftSize: number): VisemeFrame {
  const subLow = bandAverage(bins, sampleRate, fftSize, 90, 260)
  const f1 = bandAverage(bins, sampleRate, fftSize, 260, 950)
  const f2 = bandAverage(bins, sampleRate, fftSize, 950, 2600)
  const f3 = bandAverage(bins, sampleRate, fftSize, 2600, 6200)

  const rawEnergy = clamp(subLow * 0.25 + f1 * 0.45 + f2 * 0.22 + f3 * 0.08, 0, 1)
  const gate = rawEnergy > 0.045 ? (rawEnergy - 0.045) / 0.955 : 0
  const energy = clamp(Math.pow(gate, 0.78) * 1.45, 0, 1)

  // F1 dominates jaw openness; high sibilants partially close the jaw.
  const jawRaw = clamp((f1 * 1.35 + subLow * 0.35 - f3 * 0.3) * 1.45, 0, 1)
  const jawOpen = energy > 0.01 ? clamp(jawRaw * (0.35 + 0.65 * energy), 0, 1) : 0

  // Contrast F2 (wide front vowels) against subLow+F1 (rounded back vowels).
  const widthRaw = (f2 * 1.55 - (subLow * 0.95 + f1 * 0.35)) * 1.8
  const mouthWidth = energy > 0.02 ? clamp(widthRaw, -0.85, 0.9) : 0

  // Sibilants/fricatives live in F3.
  const lipTension = energy > 0.02 ? clamp(f3 * 2.1, 0, 1) : 0

  const emphasis = clamp((energy - 0.36) * 2.1, 0, 1)
  return {
    jawOpen,
    mouthWidth,
    lipTension,
    energy,
    emphasis,
    speaking: energy > 0.05,
  }
}

/**
 * Deterministic fallback speech envelope when playing audio via browser
 * speechSynthesis (which does not expose PCM samples to Web Audio).
 */
export function syntheticVisemeAt(timeSec: number, active: boolean): VisemeFrame {
  if (!active) return SILENT_VISEME
  const syllable = 0.5 + 0.5 * Math.sin(timeSec * 14.5) * Math.cos(timeSec * 5.3 + 0.7)
  const cadence = 0.5 + 0.5 * Math.sin(timeSec * 3.1 + 1.1)
  const jawOpen = clamp(syllable * (0.28 + 0.55 * cadence), 0.04, 0.85)
  const mouthWidth = clamp(Math.sin(timeSec * 6.8) * 0.45, -0.6, 0.6)
  const lipTension = clamp(0.5 + 0.5 * Math.sin(timeSec * 19.2), 0, 0.65) * 0.4
  const energy = clamp(0.25 + jawOpen * 0.7, 0, 1)
  const emphasis = clamp((cadence - 0.55) * 2.0, 0, 1)
  return { jawOpen, mouthWidth, lipTension, energy, emphasis, speaking: true }
}

/** Frame-rate independent exponential smoothing tracker for viseme animation. */
export class VisemeSmoother {
  private current: VisemeFrame = { ...SILENT_VISEME }

  reset(): void {
    this.current = { ...SILENT_VISEME }
  }

  step(target: VisemeFrame, dtSec: number): VisemeFrame {
    const dt = clamp(dtSec, 0.001, 0.1)
    const smooth = (prev: number, next: number, attackHz: number, releaseHz: number) => {
      const rate = next > prev ? attackHz : releaseHz
      const alpha = 1 - Math.exp(-rate * dt)
      return prev + (next - prev) * alpha
    }
    const jawOpen = smooth(this.current.jawOpen, target.jawOpen, 26, 15)
    const mouthWidth = smooth(this.current.mouthWidth, target.mouthWidth, 18, 12)
    const lipTension = smooth(this.current.lipTension, target.lipTension, 22, 14)
    const energy = smooth(this.current.energy, target.energy, 24, 10)
    const emphasis = smooth(this.current.emphasis, target.emphasis, 10, 4.5)
    this.current = {
      jawOpen,
      mouthWidth,
      lipTension,
      energy,
      emphasis,
      speaking: energy > 0.045 || jawOpen > 0.05,
    }
    return this.current
  }
}
