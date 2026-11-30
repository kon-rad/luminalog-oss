import { describe, it, expect, vi, beforeEach } from 'vitest'
import { transcribeAudio } from '../services/aiClient'
import { transcribeClipHandler } from './transcribeClip'

vi.mock('../services/aiClient', () => ({ transcribeAudio: vi.fn() }))

function mockRes() {
  const res: any = { statusCode: 200 }
  res.status = vi.fn((c: number) => { res.statusCode = c; return res })
  res.json = vi.fn((b: any) => { res.body = b; return res })
  return res
}

describe('transcribeClipHandler', () => {
  beforeEach(() => { vi.clearAllMocks() })

  it('returns transcript text for a valid audio body', async () => {
    ;(transcribeAudio as any).mockResolvedValue('hello world')
    const req: any = { body: Buffer.from('fake-audio') }
    const res = mockRes()
    await transcribeClipHandler(req, res)
    expect(transcribeAudio).toHaveBeenCalledOnce()
    expect(res.body).toEqual({ text: 'hello world' })
  })

  it('returns 400 on empty body', async () => {
    const req: any = { body: Buffer.alloc(0) }
    const res = mockRes()
    await transcribeClipHandler(req, res)
    expect(res.statusCode).toBe(400)
    expect(transcribeAudio).not.toHaveBeenCalled()
  })

  it('returns 500 when transcription fails', async () => {
    ;(transcribeAudio as any).mockRejectedValue(new Error('whisper down'))
    const req: any = { body: Buffer.from('x') }
    const res = mockRes()
    await transcribeClipHandler(req, res)
    expect(res.statusCode).toBe(500)
  })

  it('transcribes with Whisper only (Deepgram was removed) and passes the clip filename', async () => {
    ;(transcribeAudio as any).mockResolvedValue('whisper text')
    const audio = Buffer.from('audio')
    const req: any = { body: audio, headers: { 'content-type': 'audio/m4a' } }
    const res = mockRes()
    await transcribeClipHandler(req, res)
    expect(transcribeAudio).toHaveBeenCalledOnce()
    expect(transcribeAudio).toHaveBeenCalledWith(audio, 'clip.m4a')
    expect(res.body).toEqual({ text: 'whisper text' })
  })

  it('returns an empty transcript rather than throwing when Whisper comes back empty', async () => {
    // The client marks the entry .failed and offers Retry.
    ;(transcribeAudio as any).mockResolvedValue('')
    const req: any = { body: Buffer.from('audio'), headers: { 'content-type': 'audio/m4a' } }
    const res = mockRes()
    await transcribeClipHandler(req, res)
    expect(res.body).toEqual({ text: '' })
  })
})
