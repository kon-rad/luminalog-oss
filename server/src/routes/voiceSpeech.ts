import { Router, Request, Response } from 'express'
import { z } from 'zod'
import { KOKORO_VOICE_IDS } from '../personas/schema'
import { config } from '../config'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { requireAiConsent } from '../middleware/requireAiConsent'
import { creditsGate } from '../middleware/requireCredits'
import { aiSelection } from '../services/aiSelection'
import { emitUsage, usageContext } from '../services/usageLog'

/**
 * Speaks one sentence of a call reply while the phone's own voice model is
 * still loading.
 *
 * A local voice call synthesizes speech on the device with Kokoro. Loading
 * that model can take a while on a cold start, so until it is ready the phone
 * posts each reply sentence here and plays the returned audio. The upstream
 * model receives the exact speaker ID. The phone normally switches engines
 * between replies, since rendering can differ even for the same speaker.
 *
 * Only the assistant's reply text is sent. It was produced by the managed
 * provider one step earlier, so a user who runs calls on their own provider
 * key is refused here and keeps the on-device path.
 *
 * POST /v1/ai/voice-speech  { text, voice }
 * Returns: raw PCM, signed 16-bit little-endian, mono, 24 kHz.
 * Nothing is stored. One `voice_speech` usage line is logged per request,
 * with counts only: no text.
 */

export const voiceSpeechRouter = Router()

export const VOICE_SPEECH_MODEL = 'tts-kokoro'
export const VOICE_SPEECH_VOICES = KOKORO_VOICE_IDS
export const VOICE_SPEECH_SAMPLE_RATE = 24_000
/** Venice list price for hosted Kokoro, used for the logged estimate only. */
export const VOICE_SPEECH_USD_PER_MILLION_CHARS = 3.5

const VOICE_SPEECH_TIMEOUT_MS = 8_000
/** Warm-up and web persona video calls stream sentence chunks; keep a generous per-user cap. */
export const VOICE_SPEECH_MAX_PER_WINDOW = 180
const VOICE_SPEECH_WINDOW_MS = 10 * 60_000

const BODY_SCHEMA = z.object({
  text: z.string().trim().min(1).max(600),
  voice: z.enum(VOICE_SPEECH_VOICES),
  personaId: z.string().regex(/^[a-z0-9-]{1,80}$/).optional(),
})

const recent = new Map<string, number[]>()

/** Sliding window per user, in memory. Returns false when the user is over the cap. */
export function allowVoiceSpeech(uid: string, now = Date.now()): boolean {
  const kept = (recent.get(uid) ?? []).filter(t => now - t < VOICE_SPEECH_WINDOW_MS)
  if (kept.length >= VOICE_SPEECH_MAX_PER_WINDOW) {
    recent.set(uid, kept)
    return false
  }
  kept.push(now)
  recent.set(uid, kept)
  return true
}

export function resetVoiceSpeechLimits(): void {
  recent.clear()
}

function logVoiceSpeech(fields: Record<string, unknown>): void {
  console.log(JSON.stringify({
    event: 'voice_speech', timestamp: new Date().toISOString(), provider: 'venice',
    model: VOICE_SPEECH_MODEL, ...fields,
  }))
}

export async function voiceSpeechHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const parsed = BODY_SCHEMA.safeParse(req.body)
  if (!parsed.success) {
    res.status(400).json({ error: 'Invalid request' })
    return
  }
  // A different managed Venice chat model is fine; another provider or the user's own key is not.
  const selection = aiSelection.getStore()
  if (selection?.key || (selection?.provider && selection.provider !== 'venice')) {
    res.status(409).json({ error: 'Hosted speech is not used with a custom AI provider' })
    return
  }
  if (!config.VENICE_AI_API_KEY) {
    res.status(503).json({ error: 'Hosted speech unavailable' })
    return
  }
  const { text, voice, personaId } = parsed.data
  if (personaId) {
    const usage = usageContext.getStore()
    if (usage) usage.personaId = personaId
  }
  if (!allowVoiceSpeech(uid)) {
    logVoiceSpeech({ uid, voice, ...(personaId ? { personaId } : {}), chars: text.length, status: 429, ms: 0, audioBytes: 0, audioSeconds: 0, costUsdEstimate: 0 })
    res.status(429).json({ error: 'Too many speech requests' })
    return
  }

  const started = Date.now()
  let status = 502
  let audio: Buffer | undefined
  try {
    const upstream = await fetch(`${config.VENICE_BASE_URL ?? 'https://api.venice.ai/api/v1'}/audio/speech`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${config.VENICE_AI_API_KEY}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ model: VOICE_SPEECH_MODEL, voice, input: text, response_format: 'pcm' }),
      signal: AbortSignal.timeout(VOICE_SPEECH_TIMEOUT_MS),
    })
    status = upstream.status
    if (upstream.ok) audio = Buffer.from(await upstream.arrayBuffer())
  } catch {
    status = 504
  }

  const ok = audio !== undefined && audio.length > 0
  const audioBytes = ok ? audio!.length : 0
  logVoiceSpeech({
    uid, voice, ...(personaId ? { personaId } : {}), chars: text.length, status: ok ? 200 : status, ms: Date.now() - started,
    audioBytes,
    audioSeconds: Math.round((audioBytes / 2 / VOICE_SPEECH_SAMPLE_RATE) * 100) / 100,
    costUsdEstimate: ok ? (text.length * VOICE_SPEECH_USD_PER_MILLION_CHARS) / 1_000_000 : 0,
  })
  // Durable usage record, counts only. Priced per character from the rate card.
  emitUsage({ provider: 'venice', model: VOICE_SPEECH_MODEL, characters: text.length, failed: !ok })
  if (!ok) {
    res.status(502).json({ error: 'Hosted speech unavailable' })
    return
  }
  res.setHeader('Content-Type', 'audio/pcm')
  res.setHeader('X-Audio-Sample-Rate', String(VOICE_SPEECH_SAMPLE_RATE))
  res.setHeader('Cache-Control', 'no-store')
  res.status(200).send(audio)
}

// A caller on their own key passes the gate and gets the 409 above, as before.
voiceSpeechRouter.post('/', firebaseAuth, creditsGate({ feature: 'voice_speech', ownKey: false }), requireAiConsent, voiceSpeechHandler)
