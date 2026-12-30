import { auth } from '@/lib/firebase'
import { errorFor402, textAIHeaders } from '@/lib/api/client'
import { creditsHeaders, resolveTags } from '@/lib/credits/headers'
import { DEFAULT_PCM_SAMPLE_RATE, type PcmClip } from './pcmPlayer'

export const KOKORO_VOICES = [
  'af_heart',
  'af_bella',
  'af_nicole',
  'af_sarah',
  'bf_emma',
  'am_adam',
  'am_michael',
  'am_puck',
  'bm_fable',
  'bm_george',
] as const

export type KokoroVoiceId = (typeof KOKORO_VOICES)[number]

const VOICE_SET = new Set<string>(KOKORO_VOICES)

/** Resolves a persona's voice ID onto the supported 10-speaker Kokoro set. */
export function resolveKokoroVoice(voiceId?: string | null, gender?: string | null): KokoroVoiceId {
  if (voiceId && VOICE_SET.has(voiceId)) return voiceId as KokoroVoiceId
  if (voiceId === 'bf_isabella') return 'bf_emma'
  if (gender === 'male' || (voiceId && /^[ab]m_/.test(voiceId))) return 'am_adam'
  return 'af_bella'
}

export class HostedSpeechUnavailableError extends Error {
  readonly status: number
  constructor(status: number, message?: string) {
    super(message ?? `Hosted speech unavailable (${status})`)
    this.name = 'HostedSpeechUnavailableError'
    this.status = status
  }
}

async function getIdToken(forceRefresh: boolean): Promise<string> {
  const user = auth.currentUser
  if (!user) throw new Error('voiceSpeech: no signed-in user')
  const token = await user.getIdToken(forceRefresh)
  if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed. Please retry.')
  return token
}

export interface SynthesizeSpeechOptions {
  text: string
  voice: KokoroVoiceId
  personaId?: string
  operationId?: string
  signal?: AbortSignal
}

/**
 * Calls the same-origin `/api/ai/voice-speech` proxy backed by Argo's hosted
 * open-source Kokoro-82M (`tts-kokoro`) endpoint. Every successful request is
 * metered per character under the signed-in user's account AI usage ledger.
 */
export async function synthesizePersonaSpeech(opts: SynthesizeSpeechOptions): Promise<PcmClip> {
  const uid = auth.currentUser?.uid
  let token = await getIdToken(false)
  const path = '/api/ai/voice-speech'
  const tags = resolveTags(path, { operationId: opts.operationId })

  const requestBody = JSON.stringify({
    text: opts.text,
    voice: opts.voice,
    ...(opts.personaId ? { personaId: opts.personaId } : {}),
  })

  const post = (bearer: string) =>
    fetch(path, {
      method: 'POST',
      headers: {
        authorization: `Bearer ${bearer}`,
        ...textAIHeaders(path),
        ...creditsHeaders(path, tags),
        'content-type': 'application/json',
      },
      body: requestBody,
      signal: opts.signal,
    })

  let res = await post(token)
  if (res.status === 401) {
    if (auth.currentUser?.uid !== uid) throw new Error('Account changed. Please retry.')
    token = await getIdToken(true)
    res = await post(token)
  }

  if (res.status === 402) throw await errorFor402(path, res, 'user')
  if (!res.ok) throw new HostedSpeechUnavailableError(res.status)

  const buffer = await res.arrayBuffer()
  if (buffer.byteLength < 2) throw new HostedSpeechUnavailableError(502, 'Empty audio response')

  const headerRate = Number(res.headers.get('x-audio-sample-rate') ?? '')
  const sampleRate = Number.isFinite(headerRate) && headerRate >= 8_000 && headerRate <= 96_000
    ? headerRate
    : DEFAULT_PCM_SAMPLE_RATE

  return { buffer, sampleRate }
}

/** Fetches a CORS-clean portrait blob URL via our authenticated same-origin proxy. */
export async function fetchPortraitObjectUrl(imageUrl: string, signal?: AbortSignal): Promise<string | null> {
  const user = auth.currentUser
  if (!user) return null
  const uid = user.uid
  const proxyPath = `/api/personas/image?url=${encodeURIComponent(imageUrl)}`
  const load = async (forceRefresh: boolean) => {
    const token = await user.getIdToken(forceRefresh)
    if (auth.currentUser?.uid !== uid) return null
    return fetch(proxyPath, {
      headers: { authorization: `Bearer ${token}` },
      signal,
    })
  }
  let res = await load(false)
  if (res && res.status === 401) res = await load(true)
  if (!res || !res.ok) return null
  const blob = await res.blob()
  if (!blob.size) return null
  return URL.createObjectURL(blob)
}
