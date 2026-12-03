import { lookup } from 'node:dns/promises'
import { BlockList, isIP } from 'node:net'
import { request } from 'node:https'
import { Readable, Transform } from 'node:stream'
import { AiSelectionError, validateCustomUrl } from './aiSelection'

// Fail closed on non-global space, including IPv4-mapped IPv6 and transition
// networks. Only native global-unicast IPv6 is eligible.
const denied = new BlockList()
for (const [address, prefix] of [
  ['0.0.0.0', 8], ['10.0.0.0', 8], ['100.64.0.0', 10], ['127.0.0.0', 8],
  ['169.254.0.0', 16], ['172.16.0.0', 12], ['192.0.0.0', 24], ['192.0.2.0', 24],
  ['192.88.99.0', 24], ['192.168.0.0', 16], ['198.18.0.0', 15], ['198.51.100.0', 24],
  ['203.0.113.0', 24], ['224.0.0.0', 3],
] as const) denied.addSubnet(address, prefix, 'ipv4')
const globalV6 = new BlockList()
globalV6.addSubnet('2000::', 3, 'ipv6')
for (const [address, prefix] of [['2001::', 23], ['2001:db8::', 32], ['2002::', 16], ['3fff::', 20]] as const) {
  denied.addSubnet(address, prefix, 'ipv6')
}
export function isPublicAddress(address: string): boolean {
  const family = isIP(address)
  if (family === 4) return !denied.check(address, 'ipv4')
  return family === 6 && globalV6.check(address, 'ipv6') && !denied.check(address, 'ipv6')
}

export async function resolvePublicAddress(hostname: string): Promise<{ address: string; family: number }> {
  const host = hostname.replace(/^\[|\]$/g, '')
  const addresses = isIP(host) ? [{ address: host, family: isIP(host) }] : await lookup(host, { all: true, verbatim: true })
  if (!addresses.length || addresses.some(item => !isPublicAddress(item.address))) {
    throw new AiSelectionError('Custom endpoint must resolve only to public addresses')
  }
  return addresses[0]
}

/** Resolve once per attempt and pin that exact address at connection time. No
 * proxy, redirect following, pooled sockets or second DNS resolution is allowed.
 * TLS still verifies the original hostname. Keys only travel after validation.
 */
export async function customAiFetch(value: string, init: RequestInit): Promise<Response> {
  const url = validateCustomUrl(value)
  const pinned = await new Promise<{ address: string; family: number }>((resolve, reject) => {
    const abort = () => reject(new Error('Custom AI connection timed out'))
    if (init.signal?.aborted) { abort(); return }
    init.signal?.addEventListener('abort', abort, { once: true })
    resolvePublicAddress(url.hostname).then(resolve, reject).finally(() => init.signal?.removeEventListener('abort', abort))
  })
  return new Promise((resolve, reject) => {
    const req = request(url, {
      method: init.method ?? 'GET',
      headers: Object.fromEntries(new Headers(init.headers).entries()),
      agent: false,
      family: pinned.family,
      signal: init.signal ?? undefined,
      lookup: ((_host: string, options: { all?: boolean }, callback: Function) => {
        if (options.all) callback(null, [pinned])
        else callback(null, pinned.address, pinned.family)
      }) as any,
    }, incoming => {
      const status = incoming.statusCode ?? 502
      if (status < 200 || status >= 300) {
        incoming.resume()
        resolve(new Response(null, { status }))
        return
      }
      // The stream stays connected to the original request and ALS continuation.
      let bytes = 0
      const limited = new Transform({
        transform(chunk, _encoding, callback) {
          bytes += chunk.length
          callback(bytes > 8 * 1024 * 1024 ? new Error('Custom AI response too large') : null, chunk)
        },
      })
      incoming.on('error', () => limited.destroy(new Error('Custom AI response interrupted')))
      limited.on('close', () => incoming.destroy())
      incoming.pipe(limited)
      const stream = Readable.toWeb(limited) as ReadableStream<Uint8Array>
      resolve(new Response(stream, { status, headers: { 'Content-Type': incoming.headers['content-type'] ?? 'application/json' } }))
    })
    const deadline = setTimeout(() => req.destroy(new Error('Custom AI response timeout')), 120_000)
    req.on('close', () => clearTimeout(deadline))
    req.on('error', () => reject(new Error('Custom AI connection failed')))
    if (typeof init.body === 'string') req.write(init.body)
    req.end()
  })
}
