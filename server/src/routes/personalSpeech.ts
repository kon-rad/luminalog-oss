import { Router, json } from 'express'
import { createHash } from 'node:crypto'
import { createConnection } from 'node:net'
import { z } from 'zod'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { clientStatesAiConsent } from '../middleware/requireAiConsent'
import { allowVoiceSpeech } from './voiceSpeech'

const consent = z.literal('personal-voice-v1')
const request = z.discriminatedUnion('op', [
  z.object({ op: z.literal('key'), consent }).strict(),
  z.object({ op: z.literal('speak'), consent,
    key: z.string().length(44).base64(), packet: z.string().min(5532).max(690000).base64(),
  }).strict(),
])

export function exchange(path: string, line: string, signal: AbortSignal): Promise<Buffer> {
  return new Promise((resolve, reject) => {
    const socket = createConnection({ path, signal })
    const chunks: Buffer[] = []
    let length = 0
    const timer = setTimeout(() => socket.destroy(new Error('deadline')), 5500)
    socket.once('connect', () => socket.write(line + '\n'))
    socket.on('data', (chunk: Buffer) => {
      length += chunk.length
      if (length > 1_440_028) socket.destroy(new Error('overflow'))
      else chunks.push(chunk)
    })
    socket.once('error', reject)
    socket.once('end', () => resolve(Buffer.concat(chunks)))
    socket.once('close', () => { clearTimeout(timer); reject(new Error('closed')) })
  })
}

export function personalSpeechRouter(path: string | undefined, send = exchange) {
  const router = Router()
  let busy = false
  router.post('/', firebaseAuth, (req, res, next) => {
    res.set('Cache-Control', 'private, no-store')
    if (!path) return res.sendStatus(503)
    if (!clientStatesAiConsent(req)) return res.sendStatus(403)
    json({ limit: '680kb', inflate: false })(req, res, error => {
      if (error) res.sendStatus(400)
      else next()
    })
  }, async (req, res) => {
    const uid = (req as { uid?: string }).uid
    if (!uid || !path) return res.sendStatus(403)
    const body = request.safeParse(req.body)
    if (!body.success) return res.sendStatus(400)
    if (busy || !allowVoiceSpeech('personal/' + body.data.op + '/' + uid)) return res.sendStatus(429)
    const controller = new AbortController()
    res.once('close', () => controller.abort())
    busy = true
    try {
      const owner = createHash('sha256').update(uid).digest('hex')
      const data = await send(path, JSON.stringify({ ...body.data, owner }), controller.signal)
      const valid = body.data.op === 'key' ? data.length === 32 : data.length >= 508 && data.length % 2 === 0
      if (!valid) return res.sendStatus(503)
      res.type('application/octet-stream').send(data)
    } catch {
      if (!res.destroyed) res.sendStatus(503)
    } finally { busy = false }
  })
  return router
}
