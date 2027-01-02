import { afterEach, describe, expect, it, vi } from 'vitest'
import express from 'express'
import { once } from 'node:events'
import { createServer } from 'node:net'
import { mkdtempSync, rmdirSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { exchange, personalSpeechRouter } from './personalSpeech'

vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: (req: any, res: any, next: any) => {
    if (!req.headers.authorization) return res.sendStatus(401)
    req.uid = 'fictional'
    next()
  },
}))
vi.mock('../config', () => ({ enforceAiConsentEnabled: () => true }))
vi.mock('./voiceSpeech', () => ({ allowVoiceSpeech: () => true }))

const consent = 'personal-voice-v1'
const key = { op: 'key', consent }
const speak = { op: 'speak', consent, key: Buffer.alloc(32).toString('base64'),
  packet: Buffer.alloc(4149).toString('base64') }
const servers: ReturnType<express.Express['listen']>[] = []
afterEach(() => { servers.splice(0).forEach(s => s.close()) })

async function service(path?: string, send = exchange) {
  const app = express().use('/test', personalSpeechRouter(path, send))
  const server = app.listen(0, '127.0.0.1')
  servers.push(server)
  await once(server, 'listening')
  const address = server.address()
  if (!address || typeof address === 'string') throw new Error('missing port')
  return (body: unknown, auth = 'test', ai = 'granted') => fetch('http://127.0.0.1:' + address.port + '/test', {
    method: 'POST', body: JSON.stringify(body),
    headers: { authorization: auth, 'Content-Type': 'application/json', 'X-Argo-AI-Consent': ai },
  })
}

describe('private speech', () => {
  it('requires auth, availability and both consents, and rejects plaintext', async () => {
    const send = vi.fn()
    const off = await service()
    expect((await off(key)).status).toBe(503)
    const post = await service('/mock', send)
    expect((await post(key, '')).status).toBe(401)
    expect((await post(key, 'test', '')).status).toBe(403)
    for (const body of [{ op: 'key' }, { ...key, text: 'private' }, { ...speak, owner: 'other' },
      { ...speak, packet: '' }, { ...speak, packet: 'a'.repeat(700000) }]) {
      expect((await post(body)).status).toBe(400)
    }
    expect(send).not.toHaveBeenCalled()
  })

  it('uses a private socket and sends only a server-bound identifier and envelope', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'pv-'))
    const path = join(dir, 's')
    const seen: any[] = []
    const worker = createServer(socket => {
      let line = ''
      socket.on('data', chunk => {
        line += chunk
        if (line.endsWith('\n')) {
          const message = JSON.parse(line)
          seen.push(message)
          socket.end(Buffer.alloc(message.op === 'key' ? 32 : 508, 1))
        }
      })
    }).listen(path)
    await once(worker, 'listening')
    try {
      const post = await service(path)
      for (const body of [key, speak]) {
        const response = await post(body)
        expect(response.status).toBe(200)
        expect(response.headers.get('cache-control')).toContain('no-store')
        expect((await response.arrayBuffer()).byteLength).toBe(body === key ? 32 : 508)
      }
      expect(seen[0].owner).toMatch(/^[a-f0-9]{64}$/)
      expect(seen[1]).toEqual({ ...speak, owner: seen[0].owner })
    } finally { worker.close(); rmdirSync(dir) }
  })

  it('returns a generic failure for an offline worker or truncated audio', async () => {
    const post = await service('/mock', vi.fn().mockRejectedValueOnce(new Error('sensitive'))
      .mockResolvedValueOnce(Buffer.alloc(3)))
    for (const request of [key, speak]) {
      const res = await post(request)
      expect(res.status).toBe(503)
      expect(await res.text()).not.toContain('sensitive')
    }
  })
})
