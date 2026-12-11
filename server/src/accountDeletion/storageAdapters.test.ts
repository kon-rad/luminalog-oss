import { describe, expect, it, vi } from 'vitest'
import { AbortMultipartUploadCommand, DeleteObjectsCommand, ListMultipartUploadsCommand, ListObjectVersionsCommand, ListObjectsV2Command, type S3Client } from '@aws-sdk/client-s3'
import { deleteAccountVectors, deleteCardGameMedia, deletePrivateMedia, deleteSoulMedia } from './storageAdapters'

describe('account media deletion', () => {
  it('removes versions and multipart uploads for only the owner and verifies absence', async () => {
    let versionCalls = 0
    let uploadCalls = 0
    const sent: any[] = []
    const s3 = { send: vi.fn(async (cmd: any) => {
      sent.push(cmd)
      if (cmd instanceof ListObjectVersionsCommand) return ++versionCalls === 1 ? { Versions: [{ Key: 'users/alice/a', VersionId: 'v1' }], DeleteMarkers: [{ Key: 'users/alice/b', VersionId: 'v2' }] } : {}
      if (cmd instanceof ListMultipartUploadsCommand) return ++uploadCalls === 1 ? { Uploads: [{ Key: 'users/alice/c', UploadId: 'u1' }] } : {}
      if (cmd instanceof ListObjectsV2Command) return { KeyCount: 0 }
      return {}
    }) } as unknown as S3Client
    await deletePrivateMedia(s3, 'fixture-bucket', 'alice')
    const deleted = (sent.find(x => x instanceof DeleteObjectsCommand) as any).input.Delete.Objects
    expect(deleted).toEqual([{ Key: 'users/alice/a', VersionId: 'v1' }, { Key: 'users/alice/b', VersionId: 'v2' }])
    expect((sent.find(x => x instanceof AbortMultipartUploadCommand) as any).input.Key).toBe('users/alice/c')
  })
  it('paginates and refuses a per-object deletion failure', async () => {
    const deleted: string[] = []
    const s3 = { send: vi.fn(async (cmd: any) => {
      if (cmd instanceof ListObjectVersionsCommand) {
        if (!cmd.input.KeyMarker) return { Versions: [{ Key: 'users/alice/a', VersionId: '1' }], IsTruncated: true, NextKeyMarker: 'users/alice/a', NextVersionIdMarker: '1' }
        return { Versions: [{ Key: 'users/alice/b', VersionId: '2' }] }
      }
      if (cmd instanceof DeleteObjectsCommand) {
        deleted.push((cmd.input as any).Delete.Objects[0].Key)
        return deleted.length === 2 ? { Errors: [{ Code: 'AccessDenied' }] } : {}
      }
      return {}
    }) } as unknown as S3Client
    await expect(deletePrivateMedia(s3, 'bucket', 'alice')).rejects.toThrow('Media version deletion incomplete')
    expect(deleted).toEqual(['users/alice/a', 'users/alice/b'])
  })
  it('fails closed on partial failures and does not delete an unexpected key', async () => {
    const s3 = { send: vi.fn(async (cmd: any) => cmd instanceof ListObjectVersionsCommand ? { Versions: [{ Key: 'users/bob/a', VersionId: 'v1' }] } : {}) } as unknown as S3Client
    await expect(deletePrivateMedia(s3, 'bucket', 'alice')).rejects.toThrow('Invalid version listing')
    expect(s3.send).toHaveBeenCalledTimes(1)
  })
  it('reports if objects remain after deletion', async () => {
    const s3 = { send: vi.fn(async (cmd: any) => cmd instanceof ListObjectsV2Command ? { KeyCount: 1 } : {}) } as unknown as S3Client
    await expect(deletePrivateMedia(s3, 'bucket', 'alice')).rejects.toThrow('Media objects remain')
  })
})

describe('account vector deletion', () => {
  it('deletes and verifies the matching owner only', async () => {
    const collection = { delete: vi.fn().mockResolvedValue(undefined), get: vi.fn().mockResolvedValue({ ids: [] }) }
    await deleteAccountVectors(collection, 'alice')
    expect(collection.delete).toHaveBeenCalledWith({ where: { userId: { $eq: 'alice' } } })
  })
  it('fails when derived records remain', async () => {
    const collection = { delete: vi.fn(), get: vi.fn().mockResolvedValue({ ids: ['left'] }) }
    await expect(deleteAccountVectors(collection, 'alice')).rejects.toThrow('Account vectors remain')
  })
})


describe('public card-game media deletion', () => {
  it('deletes only the exact answer key, preserving matching prefixes', async () => {
    let list = 0
    const sent: any[] = []
    const s3 = { send: vi.fn(async (cmd: any) => {
      sent.push(cmd)
      if (cmd instanceof ListObjectVersionsCommand) return ++list === 1 ? { Versions: [
        { Key: 'public/cardgame/A/one.webm', VersionId: '1' },
        { Key: 'public/cardgame/A/one.webm-other', VersionId: '2' },
      ] } : { Versions: [{ Key: 'public/cardgame/A/one.webm-other', VersionId: '2' }] }
      return {}
    }) } as unknown as S3Client
    await deleteCardGameMedia(s3, 'bucket', 'public/cardgame/A/one.webm')
    expect((sent.find(x => x instanceof DeleteObjectsCommand) as any).input.Delete.Objects).toEqual([{ Key: 'public/cardgame/A/one.webm', VersionId: '1' }])
  })
  it('refuses keys outside the card-game prefix', async () => {
    const s3 = { send: vi.fn() } as unknown as S3Client
    await expect(deleteCardGameMedia(s3, 'bucket', 'users/bob/one')).rejects.toThrow('Invalid card-game key')
    expect(s3.send).not.toHaveBeenCalled()
  })
})

describe('soul image deletion', () => {
  it('only accepts canonical numeric NFT image keys', async () => {
    const s3 = { send: vi.fn().mockResolvedValue({}) } as unknown as S3Client
    await expect(deleteSoulMedia(s3, 'bucket', 'soul/42/hero.png')).resolves.toBeUndefined()
    await expect(deleteSoulMedia(s3, 'bucket', 'soul/../hero.png')).rejects.toThrow('Invalid soul image key')
    await expect(deleteSoulMedia(s3, 'bucket', 'users/other/hero.png')).rejects.toThrow('Invalid soul image key')
  })
})
