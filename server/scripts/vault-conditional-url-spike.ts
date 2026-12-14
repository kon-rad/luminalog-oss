/**
 * Spike: do conditional writes hold through presigned URLs?
 *
 * Signs vault object URLs with the same code the API uses and sends them with
 * plain fetch, the way a client would. It checks that:
 *   1. the first pointer put with `If-None-Match: *` succeeds,
 *   2. a second `If-None-Match: *` on the now existing key fails with 412,
 *   3. a put with a stale `If-Match` fails with 412,
 *   4. a put with the current `If-Match` succeeds,
 *   5. a URL signed for one condition is refused (403) when the client drops
 *      the header or sends a different value.
 *
 * Run it against a local S3-compatible server only. It refuses any endpoint
 * that is not loopback unless --allow-remote is passed, and it writes under a
 * random `users/spike-<random>/` prefix that it removes afterwards.
 *
 *   npx tsx scripts/vault-conditional-url-spike.ts \
 *     --endpoint http://127.0.0.1:9000 --bucket vault-spike \
 *     --access-key <key> --secret-key <secret> [--region us-east-1] [--create-bucket]
 */
import { randomBytes } from 'crypto'
import { CreateBucketCommand, DeleteObjectCommand, S3Client } from '@aws-sdk/client-s3'
import { planVaultObject, signVaultObject, type SignedVaultObject } from '../src/services/vault/objectUrls'

function readArgs(argv: string[]): Record<string, string | true> {
  const args: Record<string, string | true> = {}
  for (let i = 0; i < argv.length; i++) {
    const name = argv[i]
    if (!name.startsWith('--')) throw new Error(`Unexpected argument: ${name}`)
    const next = argv[i + 1]
    if (next === undefined || next.startsWith('--')) args[name.slice(2)] = true
    else { args[name.slice(2)] = next; i++ }
  }
  return args
}

function required(args: Record<string, string | true>, name: string): string {
  const value = args[name]
  if (typeof value !== 'string' || value.length === 0) throw new Error(`Missing --${name}`)
  return value
}

interface Check { name: string; expected: string; got: string; pass: boolean }

async function main(): Promise<void> {
  const args = readArgs(process.argv.slice(2))
  const endpoint = required(args, 'endpoint')
  const bucket = required(args, 'bucket')
  const host = new URL(endpoint).hostname
  if (!['localhost', '127.0.0.1', '[::1]', '::1'].includes(host) && args['allow-remote'] !== true) {
    throw new Error(`Refusing the non-loopback endpoint ${host}. This spike is for a local test server.`)
  }

  const client = new S3Client({
    endpoint,
    region: typeof args.region === 'string' ? args.region : 'us-east-1',
    forcePathStyle: true,
    credentials: { accessKeyId: required(args, 'access-key'), secretAccessKey: required(args, 'secret-key') },
  })
  if (args['create-bucket'] === true) {
    await client.send(new CreateBucketCommand({ Bucket: bucket })).catch(err => {
      if (!/BucketAlready/.test(String(err?.name))) throw err
    })
  }

  const uid = `spike-${randomBytes(6).toString('hex')}`
  const segmentKey = `vault/segments/ab/${randomBytes(16).toString('hex')}`
  const checks: Check[] = []

  const sign = (request: Record<string, unknown>) => signVaultObject(planVaultObject(uid, request), { client, bucket })
  const send = async (signed: SignedVaultObject, body?: string, headers: Record<string, string> = signed.headers) => {
    const res = await fetch(signed.url, { method: signed.method, headers, body })
    const text = await res.text()
    return { status: res.status, etag: res.headers.get('etag'), text }
  }
  const record = (name: string, expected: number[], status: number) => {
    checks.push({ name, expected: expected.join(' or '), got: String(status), pass: expected.includes(status) })
  }

  try {
    const first = await send(await sign({ key: 'vault/current', op: 'put', contentType: 'application/json', ifNoneMatch: '*' }), '{"revision":1}')
    record('first pointer put, If-None-Match: *', [200], first.status)

    const again = await send(await sign({ key: 'vault/current', op: 'put', contentType: 'application/json', ifNoneMatch: '*' }), '{"revision":99}')
    record('If-None-Match: * on the existing pointer', [412], again.status)

    const head = await send(await sign({ key: 'vault/current', op: 'head' }))
    record('head of the pointer', [200], head.status)
    const etag = first.etag ?? head.etag
    if (!etag) throw new Error('The server returned no ETag for the pointer')

    const stale = await send(
      await sign({ key: 'vault/current', op: 'put', contentType: 'application/json', ifMatch: '"00000000000000000000000000000000"' }),
      '{"revision":98}',
    )
    record('pointer put, stale If-Match', [412], stale.status)

    const signedCurrent = await sign({ key: 'vault/current', op: 'put', contentType: 'application/json', ifMatch: etag })
    const dropped = await send(signedCurrent, '{"revision":97}', { 'Content-Type': 'application/json' })
    record('URL signed for If-Match, header dropped', [403], dropped.status)
    const swapped = await send(signedCurrent, '{"revision":96}', { 'Content-Type': 'application/json', 'If-Match': '"11111111111111111111111111111111"' })
    record('URL signed for If-Match, different value sent', [403], swapped.status)

    const current = await send(signedCurrent, '{"revision":2}')
    record('pointer put, current If-Match', [200], current.status)

    const reused = await send(signedCurrent, '{"revision":95}')
    record('same URL again, now stale', [412], reused.status)

    const read = await send(await sign({ key: 'vault/current', op: 'get' }))
    checks.push({ name: 'pointer holds revision 2', expected: '{"revision":2}', got: read.text, pass: read.text === '{"revision":2}' })

    const segment = await send(await sign({ key: segmentKey, op: 'put' }), 'segment-bytes')
    record('new segment put, If-None-Match: *', [200], segment.status)
    const segmentAgain = await send(await sign({ key: segmentKey, op: 'put' }), 'other-bytes')
    record('segment put again, If-None-Match: *', [412], segmentAgain.status)
    const segmentBlind = await send(await sign({ key: segmentKey, op: 'put' }), 'other-bytes', { 'Content-Type': 'application/octet-stream' })
    record('segment URL, If-None-Match dropped', [403], segmentBlind.status)
  } finally {
    for (const key of ['vault/current', segmentKey]) {
      await client.send(new DeleteObjectCommand({ Bucket: bucket, Key: `users/${uid}/${key}` })).catch(() => {})
    }
  }

  for (const check of checks) {
    console.log(`${check.pass ? 'PASS' : 'FAIL'}  ${check.name}: expected ${check.expected}, got ${check.got}`)
  }
  const failed = checks.filter(check => !check.pass).length
  console.log(failed === 0 ? `All ${checks.length} checks passed.` : `${failed} of ${checks.length} checks failed.`)
  if (failed > 0) process.exitCode = 1
}

main().catch(err => {
  console.error(err instanceof Error ? err.message : err)
  process.exitCode = 1
})
