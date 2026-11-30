import { Request, Response } from 'express'
import { transcribeAudio } from '../services/aiClient'

// Stateless clip transcription for voice/video JOURNAL ENTRIES: raw audio in
// (via express.raw), { text } out. No S3 read, no Firestore write — the clip is
// transcribed in memory and discarded. Whisper only (Deepgram was removed
// 2026-12-01). (Text-field dictation is separate and on-device.)
export async function transcribeClipHandler(req: Request, res: Response): Promise<void> {
  const body = req.body as Buffer | undefined
  if (!body || body.length === 0) {
    res.status(400).json({ error: 'Empty audio body' })
    return
  }
  const contentType = (req.headers?.['content-type'] as string | undefined) || 'audio/m4a'
  try {
    const text = await transcribeAudio(body, 'clip.m4a')
    res.json({ text })
  } catch (err) {
    console.error('[ai/transcribe-clip]', err)
    res.status(500).json({ error: 'Transcription failed' })
  }
}
