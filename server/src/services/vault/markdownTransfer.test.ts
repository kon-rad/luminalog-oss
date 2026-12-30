import { expect, it, vi } from 'vitest'
import { S3Client } from '@aws-sdk/client-s3'
import { markdownRequest } from './markdownStorage'
import type { SqlCatalogStore } from './catalogStore'

const storage = new S3Client({region:'us-east-1', credentials:{accessKeyId:'example', secretAccessKey:'test-only'}})
const binding = { vaultId:'e231803e-4b15-4725-adbd-4242015acb37', storageGeneration:4,
  format:'argo-md/1', digest:'a'.repeat(64) }
const withMarkdown = vi.fn(async (_uid,_vault,_generation,_write,fn)=>fn({}))
const store = { withMarkdown } as unknown as SqlCatalogStore

it('scopes large transfers to the owner, generation, size and digest', async () => {
  const result = await markdownRequest(store,storage,'private-test','owner',
    {...binding,op:'assetWrite',length:9000000})
  expect(withMarkdown).toHaveBeenLastCalledWith('owner',binding.vaultId,4,true,expect.any(Function))
  const url = new URL(result.url!)
  expect(url.pathname).toBe('/users/owner/vault/markdown/v1/assets/'+binding.digest)
  expect(url.searchParams.get('X-Amz-SignedHeaders')).toContain('if-none-match')
  expect(url.searchParams.get('X-Amz-SignedHeaders')).toContain('content-length')
  expect(url.searchParams.get('x-amz-checksum-sha256')).toBe(Buffer.from(binding.digest,'hex').toString('base64'))
  const read = await markdownRequest(store,storage,'private-test','owner',{...binding,op:'assetRead'})
  expect(new URL(read.url!).pathname).toBe(url.pathname)
  expect(withMarkdown).toHaveBeenLastCalledWith('owner',binding.vaultId,4,false,expect.any(Function))
  for (const change of [{digest:'../other'},{length:2**31},{uid:'other'}])
    await expect(markdownRequest(store,storage,'private-test','owner',
      {...binding,op:'assetWrite',length:9000000,...change})).rejects.toThrow('invalid_request')
})
