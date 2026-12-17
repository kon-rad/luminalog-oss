import { expect, it } from 'vitest'
import { HeadObjectCommand, type S3Client } from '@aws-sdk/client-s3'
import { hash, objectWriter } from './itemFiles'
import { vaultRootForUid } from './objectUrls'

it('creates conditionally, replaces by ETag, skips replay and never overwrites media', async () => {
  const writes: Record<string, unknown>[] = []
  let current: Buffer | undefined
  const client = {
    async send(command: any) {
      if (command instanceof HeadObjectCommand) {
        if (!current) throw { $metadata: { httpStatusCode: 404 } }
        return { ETag: '"prior"', Metadata: { sha256: hash(current) } }
      }
      writes.push(command.input)
      current = command.input.Body
    },
  } as unknown as S3Client
  const put = objectWriter(client, 'test', 'owner')
  const key = 'vault/items/' + hash('id')
  await put(key, Buffer.from('one'))
  await put(key, Buffer.from('two'))
  await put(key, Buffer.from('two'))
  await expect(put('vault/objects/existing', Buffer.from('other'))).rejects.toThrow('Media already exists')
  expect(writes).toHaveLength(2)
  const Key = vaultRootForUid('owner') + key
  expect(writes[0]).toMatchObject({ Key, IfNoneMatch: '*' })
  expect(writes[1]).toMatchObject({ Key, IfMatch: '"prior"' })
})
