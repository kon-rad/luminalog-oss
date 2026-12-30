import { describe, expect, it, vi } from 'vitest'
vi.mock('@/lib/firebase', () => ({ auth: { currentUser: null } }))
import { SentenceChunker, sanitizeForSpeech } from './sentenceChunker'
import {
  extractFormantTargets,
  SILENT_VISEME,
  syntheticVisemeAt,
  VisemeSmoother,
} from './visemeAnalyzer'
import { decodePcm16Le } from './pcmPlayer'
import {
  BlinkController,
  buildPortraitRigFromLandmarks,
  deformPortraitVertices,
  triangulatePoints,
} from './faceRig'
import { resolveKokoroVoice } from './voiceSpeechClient'

describe('SentenceChunker & sanitizeForSpeech', () => {
  it('strips markdown syntax while keeping readable prose', () => {
    expect(sanitizeForSpeech('**Hello** _there_, check [Argo](https://myargoquest.com) and `code`.')).toBe(
      'Hello there, check Argo and code.',
    )
  })

  it('streams sentence chunks without breaking abbreviations or decimals', () => {
    const chunker = new SentenceChunker()
    const emitted: string[] = []
    emitted.push(...chunker.push('Dr. Aristotle measured 3.14 '))
    expect(emitted).toEqual([])
    emitted.push(...chunker.push('circles in Athens today. Next we '))
    expect(emitted).toEqual(['Dr. Aristotle measured 3.14 circles in Athens today.'])
    emitted.push(...chunker.push('walk the Lyceum!'))
    emitted.push(...chunker.flush())
    expect(emitted).toEqual([
      'Dr. Aristotle measured 3.14 circles in Athens today.',
      'Next we walk the Lyceum!',
    ])
  })

  it('splits over-long sentences cleanly below the API length cap', () => {
    const chunker = new SentenceChunker()
    const longText = Array.from({ length: 30 }, (_, i) => `clause number ${i + 1},`).join(' ')
    const chunks = [...chunker.push(longText), ...chunker.flush()]
    expect(chunks.length).toBeGreaterThan(1)
    for (const c of chunks) {
      expect(c.length).toBeLessThanOrEqual(380)
      expect(c.length).toBeGreaterThan(0)
    }
  })
})

describe('VisemeAnalyzer & PCM decoding', () => {
  it('extracts silence from zeroed FFT bins and jaw opening from F1 vowel energy', () => {
    const silent = extractFormantTargets(new Uint8Array(256), 24_000, 512)
    expect(silent.speaking).toBe(false)
    expect(silent.jawOpen).toBe(0)

    const bins = new Uint8Array(256)
    // Populate F1 band (~300 to 800 Hz -> bins ~6 to 17 at 24 kHz / 512).
    for (let i = 6; i <= 17; i++) bins[i] = 220
    const vowel = extractFormantTargets(bins, 24_000, 512)
    expect(vowel.speaking).toBe(true)
    expect(vowel.jawOpen).toBeGreaterThan(0.35)
    expect(vowel.energy).toBeGreaterThan(0.3)
  })

  it('smooths transitions smoothly and returns synthetic speech envelopes when active', () => {
    const smoother = new VisemeSmoother()
    const active = syntheticVisemeAt(0.7, true)
    expect(active.speaking).toBe(true)
    expect(active.jawOpen).toBeGreaterThan(0)
    const stepped = smoother.step(active, 1 / 60)
    expect(stepped.jawOpen).toBeGreaterThan(0)
    expect(stepped.jawOpen).toBeLessThanOrEqual(active.jawOpen)
    expect(syntheticVisemeAt(0.7, false)).toEqual(SILENT_VISEME)
  })

  it('decodes 16-bit signed little-endian PCM accurately', () => {
    const buf = new ArrayBuffer(6)
    const view = new DataView(buf)
    view.setInt16(0, 0, true)
    view.setInt16(2, 16_384, true)
    view.setInt16(4, -32_768, true)
    const samples = decodePcm16Le(buf)
    expect(samples.length).toBe(3)
    expect(samples[0]).toBeCloseTo(0, 5)
    expect(samples[1]).toBeCloseTo(0.5, 4)
    expect(samples[2]).toBeCloseTo(-1, 5)
  })
})

describe('Portrait faceRig triangulation & deformation', () => {
  function syntheticLandmarks(): { x: number; y: number }[] {
    const pts = Array.from({ length: 478 }, () => ({ x: 0.5, y: 0.5 }))
    // Key anatomical landmarks on a frontal face.
    pts[10] = { x: 0.5, y: 0.2 } // forehead
    pts[152] = { x: 0.5, y: 0.78 } // chin
    pts[234] = { x: 0.28, y: 0.48 } // left cheek
    pts[454] = { x: 0.72, y: 0.48 } // right cheek
    pts[61] = { x: 0.4, y: 0.62 } // mouth left
    pts[291] = { x: 0.6, y: 0.62 } // mouth right
    pts[78] = { x: 0.42, y: 0.62 } // inner left
    pts[308] = { x: 0.58, y: 0.62 } // inner right
    pts[13] = { x: 0.5, y: 0.618 } // upper inner lip
    pts[14] = { x: 0.5, y: 0.622 } // lower inner lip
    pts[33] = { x: 0.36, y: 0.42 }
    pts[133] = { x: 0.44, y: 0.42 }
    pts[159] = { x: 0.4, y: 0.4 }
    pts[145] = { x: 0.4, y: 0.44 }
    pts[362] = { x: 0.56, y: 0.42 }
    pts[263] = { x: 0.64, y: 0.42 }
    pts[386] = { x: 0.6, y: 0.4 }
    pts[374] = { x: 0.6, y: 0.44 }
    // Spread remaining landmarks gently around the face so Delaunay has non-coincident vertices.
    for (let i = 0; i < 478; i++) {
      if (pts[i].x === 0.5 && pts[i].y === 0.5) {
        const angle = (i / 478) * Math.PI * 2
        const r = 0.08 + ((i * 37) % 100) * 0.0014
        pts[i] = { x: 0.5 + Math.cos(angle) * r, y: 0.48 + Math.sin(angle) * r * 1.1 }
      }
    }
    return pts
  }

  it('triangulates a unit square cleanly without out-of-range indices', () => {
    const tris = triangulatePoints([
      { x: 0, y: 0 },
      { x: 1, y: 0 },
      { x: 1, y: 1 },
      { x: 0, y: 1 },
      { x: 0.5, y: 0.5 },
    ])
    expect(tris.length).toBe(4)
    for (const [a, b, c] of tris) {
      expect(a).toBeLessThan(5)
      expect(b).toBeLessThan(5)
      expect(c).toBeLessThan(5)
    }
  })

  it('builds a rig from 478 landmarks and opens the jaw & blinks eyelids smoothly', () => {
    const rig = buildPortraitRigFromLandmarks(syntheticLandmarks())
    expect(rig).not.toBeNull()
    expect(rig!.triangles.length).toBeGreaterThan(20)

    const rest = deformPortraitVertices(rig!, {
      viseme: SILENT_VISEME,
      blink: 0,
      timeSec: 0,
      callState: 'idle',
    })
    const open = deformPortraitVertices(rig!, {
      viseme: { jawOpen: 0.9, mouthWidth: 0.3, lipTension: 0, energy: 0.8, emphasis: 0.7, speaking: true },
      blink: 1,
      timeSec: 1.2,
      callState: 'speaking',
    })

    const lowerLipIdx = rig!.vertices.findIndex(v => v.role === 'lowerInnerLip')
    const upperLidIdx = rig!.vertices.findIndex(v => v.role === 'leftUpperLid')
    expect(lowerLipIdx).toBeGreaterThan(-1)
    expect(upperLidIdx).toBeGreaterThan(-1)
    // Lower lip moves downward (+y) when jaw opens.
    expect(open[lowerLipIdx].y).toBeGreaterThan(rest[lowerLipIdx].y + 0.01)
    // Upper eyelid moves toward lower eyelid when blinking.
    expect(open[upperLidIdx].y).not.toBe(rest[upperLidIdx].y)
  })

  it('triggers realistic blinks over time', () => {
    const blinker = new BlinkController()
    let maxBlink = 0
    for (let t = 0; t < 6; t += 0.02) {
      maxBlink = Math.max(maxBlink, blinker.update(t))
    }
    expect(maxBlink).toBeGreaterThan(0.8)
  })

  it('maps Kokoro speaker IDs and legacy aliases onto the 10-speaker set', () => {
    expect(resolveKokoroVoice('bm_fable', 'male')).toBe('bm_fable')
    expect(resolveKokoroVoice('bf_isabella', 'female')).toBe('bf_emma')
    expect(resolveKokoroVoice(undefined, 'male')).toBe('am_adam')
    expect(resolveKokoroVoice(undefined, 'female')).toBe('af_bella')
  })
})
