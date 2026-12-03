import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { PassThrough } from 'node:stream'
import { EventEmitter } from 'node:events'

vi.mock('node:dns/promises', () => ({ lookup: vi.fn() }))
vi.mock('node:https', () => ({ request: vi.fn() }))
import { lookup } from 'node:dns/promises'
import { request } from 'node:https'
import { customAiFetch, isPublicAddress, resolvePublicAddress } from './customAiTransport'

beforeEach(() => { vi.clearAllMocks() })
afterEach(() => { vi.useRealTimers() })

describe('custom endpoint SSRF boundary', () => {
  it.each(['127.0.0.1', '10.2.3.4', '169.254.169.254', '100.100.100.200', '0.0.0.0', '192.168.1.1', '172.20.1.1', '192.0.2.1', '198.18.0.1', '224.0.0.1', '255.255.255.255', '::1', '::', 'fc00::1', 'fe80::1', '::ffff:127.0.0.1', '::ffff:8.8.8.8', '2001:db8::1', '2002:7f00:1::', '64:ff9b::7f00:1'])('rejects non-public address %s', address => {
    expect(isPublicAddress(address)).toBe(false)
  })
  it.each(['8.8.8.8', '1.1.1.1', '2606:4700:4700::1111'])('accepts global address %s', address => {
    expect(isPublicAddress(address)).toBe(true)
  })
  it('rejects mixed public/private DNS answers before sending a key', async () => {
    vi.mocked(lookup).mockResolvedValue([{ address: '8.8.8.8', family: 4 }, { address: '127.0.0.1', family: 4 }] as any)
    await expect(customAiFetch('https://api.example/v1/models', { headers: { Authorization: 'Bearer secret' } })).rejects.toThrow('only to public')
    expect(request).not.toHaveBeenCalled()
  })
  it.each(['https://127.0.0.1/v1', 'https://[::1]/v1', 'https://2130706433/v1', 'https://0x7f000001/v1'])('blocks normalized loopback literal %s', async url => {
    await expect(customAiFetch(url, {})).rejects.toThrow('only to public')
    expect(request).not.toHaveBeenCalled()
  })
  it.each(['http://api.example', 'https://user:password@api.example', 'https://api.example?token=key', 'https://api.example/#fragment'])('rejects unsafe URL %s', async url => {
    await expect(customAiFetch(url, {})).rejects.toThrow()
    expect(lookup).not.toHaveBeenCalled()
    expect(request).not.toHaveBeenCalled()
  })
  it('pins the validated DNS address and honors both Node lookup callback forms; never follows redirects', async () => {
    vi.mocked(lookup).mockResolvedValue([{ address: '8.8.8.8', family: 4 }] as any)
    const write = vi.fn()
    vi.mocked(request).mockImplementation(((url: URL, options: any, callback: Function) => {
      expect(url.hostname).toBe('api.example')
      expect(options.agent).toBe(false)
      expect(options.family).toBe(4)
      const single = vi.fn(); options.lookup('api.example', {}, single)
      expect(single).toHaveBeenCalledWith(null, '8.8.8.8', 4)
      const all = vi.fn(); options.lookup('api.example', { all: true }, all)
      expect(all).toHaveBeenCalledWith(null, [{ address: '8.8.8.8', family: 4 }])
      const req = new EventEmitter() as any
      req.write = write
      req.end = () => {
        const incoming = new PassThrough() as any
        incoming.statusCode = 302
        incoming.headers = { location: 'http://169.254.169.254/credentials' }
        callback(incoming)
        incoming.end('raw upstream secret')
        req.emit('close')
      }
      return req
    }) as any)
    const response = await customAiFetch('https://api.example/v1/models', { headers: { Authorization: 'Bearer key' } })
    expect(response.status).toBe(302)
    expect(await response.text()).toBe('')
    expect(request).toHaveBeenCalledTimes(1)
    expect(lookup).toHaveBeenCalledTimes(1)
  })
  it('aborts while DNS lookup is pending without opening a connection', async () => {
    vi.mocked(lookup).mockReturnValue(new Promise(() => {}) as any)
    const controller = new AbortController()
    const pending = customAiFetch('https://api.example/v1', { signal: controller.signal })
    controller.abort()
    await expect(pending).rejects.toThrow('timed out')
    expect(request).not.toHaveBeenCalled()
  })
  it('resolves public IPv6 literals without DNS', async () => {
    expect(await resolvePublicAddress('[2606:4700:4700::1111]')).toEqual({ address: '2606:4700:4700::1111', family: 6 })
    expect(lookup).not.toHaveBeenCalled()
  })
})
