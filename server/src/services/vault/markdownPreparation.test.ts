import { Readable } from 'node:stream'
import { createHash } from 'node:crypto'
import { describe, it, expect, vi } from 'vitest'
import type { S3Client } from '@aws-sdk/client-s3'
import type { AccountState } from './catalogStore'
import { prepareMarkdown } from './markdownStorage'

const base = { format: 'argo-md/1', vaultId: 'e231803e-4b15-4725-adbd-4242015acb37',
  revision: 6, storageGeneration: 1, manifest: 'b'.repeat(64) }
const store = { getAccount: async () => ({ ...base, backend: 'vault', storageKind: 'argo_s3',
  headRevision: base.revision, headManifestSha256: base.manifest } as unknown as AccountState) }
const media = { ...base, op: 'copyMedia', ref: 'journals/test/video', sha: null }
const run = (send: ReturnType<typeof vi.fn>, body: unknown) =>
  prepareMarkdown(store, { send } as unknown as S3Client, 'bucket', 'owner', body)

describe('encrypted Markdown preparation', () => {
  it('rejects stale heads and non-media before S3', async () => {
    const send = vi.fn()
    for (const change of [{ revision: 5 }, { ref: 'vault/current' }, { ref: '../someone' }, { uid: 'other' }]) {
      await expect(run(send, { ...media, ...change })).rejects.toThrow()
    }
    expect(send).not.toHaveBeenCalled()
  })
  it('skips only missing legacy objects', async () => {
    const send = vi.fn().mockRejectedValue({ name: 'NoSuchKey' })
    await expect(run(send, media)).resolves.toEqual({ missing: true })
    await expect(run(send, { ...media, ref: 'vault/objects/ab/' + 'a'.repeat(32) })).rejects.toBeTruthy()
    send.mockRejectedValue({ name: 'AccessDenied' })
    await expect(run(send, media)).rejects.toBeTruthy()
  })
  it('checks framed media across chunk boundaries and verifies copy checksum', async () => {
    const data = Buffer.concat([Buffer.from('4c4c4d31000010000000001f', 'hex'), Buffer.alloc(31)])
    const hash = createHash('sha256').update(data).digest()
    const send = vi.fn().mockResolvedValueOnce({ Body: Readable.from([...data].map(b => Buffer.from([b]))), ETag: 'etag' })
      .mockRejectedValueOnce({ name: 'NotFound' }).mockResolvedValueOnce({})
      .mockResolvedValueOnce({ ChecksumSHA256: hash.toString('base64') })
    await expect(run(send, media)).resolves.toEqual({ bytes: 3, digest: hash.toString('hex') })
    expect(send.mock.calls[2][0].input).toMatchObject({ CopySourceIfMatch: 'etag',
      CopySource: 'bucket/users/owner/journals/test/video', Key: 'users/owner/vault/staging/markdown/assets/' + hash.toString('hex') })
  })
  it('verifies document readback under the source manifest', async () => {
    const data = Buffer.from(JSON.stringify({ revision: 1, envelope: { v: 1, alg: 'A256GCM',
      iv: Buffer.alloc(12).toString('base64'), ct: 'YQ==', tag: Buffer.alloc(16).toString('base64') } }))
    const send = vi.fn().mockResolvedValueOnce({}).mockResolvedValueOnce({ ContentLength: data.length,
      Body: { transformToByteArray: async () => data } })
    const body = { ...base, op: 'stageDocument', address: 'c'.repeat(64), bytes: data.toString('base64') }
    const digest = createHash('sha256').update(data).digest('hex')
    await expect(run(send, body)).resolves.toEqual({ digest })
    expect(send.mock.calls[0][0].input.Key).toBe('users/owner/vault/staging/markdown/1/' + base.manifest +
      '/documents/' + body.address + '/' + digest)
  })
})
