import { AbortMultipartUploadCommand, DeleteObjectsCommand, ListMultipartUploadsCommand, ListObjectVersionsCommand, ListObjectsV2Command, type ListObjectVersionsCommandOutput, type ListMultipartUploadsCommandOutput, type S3Client } from '@aws-sdk/client-s3'

/** Purge and verify an owner's private media prefix. Called only after all
 * issued uploads have expired and in-flight upload-url requests are drained. */
export async function deletePrivateMedia(s3: S3Client, bucket: string, uid: string): Promise<void> {
  if (!uid || uid.includes('/') || uid === '.' || uid === '..') throw new Error('Invalid account identifier')
  const prefix = `users/${uid}/`
  let keyMarker: string | undefined
  let versionMarker: string | undefined
  do {
    const page: ListObjectVersionsCommandOutput = await s3.send(new ListObjectVersionsCommand({ Bucket: bucket, Prefix: prefix, KeyMarker: keyMarker, VersionIdMarker: versionMarker }))
    const objects = [...(page.Versions ?? []), ...(page.DeleteMarkers ?? [])].map(item => {
      if (!item.Key?.startsWith(prefix) || !item.VersionId) throw new Error('Invalid version listing')
      return { Key: item.Key, VersionId: item.VersionId }
    })
    if (objects.length) {
      const result = await s3.send(new DeleteObjectsCommand({ Bucket: bucket, Delete: { Objects: objects, Quiet: true } }))
      if (result.Errors?.length) throw new Error('Media version deletion incomplete')
    }
    if (page.IsTruncated && !page.NextKeyMarker) throw new Error('Missing version pagination cursor')
    keyMarker = page.IsTruncated ? page.NextKeyMarker : undefined
    versionMarker = page.IsTruncated ? page.NextVersionIdMarker : undefined
  } while (keyMarker)

  let key: string | undefined
  let upload: string | undefined
  do {
    const page: ListMultipartUploadsCommandOutput = await s3.send(new ListMultipartUploadsCommand({ Bucket: bucket, Prefix: prefix, KeyMarker: key, UploadIdMarker: upload }))
    for (const item of page.Uploads ?? []) {
      if (!item.Key?.startsWith(prefix) || !item.UploadId) throw new Error('Invalid multipart listing')
      await s3.send(new AbortMultipartUploadCommand({ Bucket: bucket, Key: item.Key, UploadId: item.UploadId }))
    }
    if (page.IsTruncated && !page.NextKeyMarker) throw new Error('Missing multipart pagination cursor')
    key = page.IsTruncated ? page.NextKeyMarker : undefined
    upload = page.IsTruncated ? page.NextUploadIdMarker : undefined
  } while (key)

  // The version API should include unversioned objects, but independently
  // check visible objects and fail closed on an incomplete removal.
  const remaining = await s3.send(new ListObjectsV2Command({ Bucket: bucket, Prefix: prefix, MaxKeys: 1 }))
  if ((remaining.KeyCount ?? remaining.Contents?.length ?? 0) > 0) throw new Error('Media objects remain')
  const versions = await s3.send(new ListObjectVersionsCommand({ Bucket: bucket, Prefix: prefix, MaxKeys: 1 }))
  if ((versions.Versions?.length ?? 0) || (versions.DeleteMarkers?.length ?? 0)) throw new Error('Media versions remain')
  const uploads = await s3.send(new ListMultipartUploadsCommand({ Bucket: bucket, Prefix: prefix, MaxUploads: 1 }))
  if (uploads.Uploads?.length) throw new Error('Multipart uploads remain')
}

export interface AccountVectorCollection {
  delete(args: { where: { userId: { $eq: string } } }): Promise<unknown>
  get(args: { where: { userId: { $eq: string } }; limit: number; include: any[] }): Promise<{ ids: string[] }>
}

/** Delete one account's derived vectors and independently check the result. */
export async function deleteAccountVectors(collection: AccountVectorCollection, uid: string): Promise<void> {
  if (!uid || uid.includes('/')) throw new Error('Invalid account identifier')
  const where = { userId: { $eq: uid } }
  await collection.delete({ where })
  const remaining = await collection.get({ where, limit: 1, include: [] })
  if (remaining.ids.length) throw new Error('Account vectors remain')
}

/** Delete exactly one public card-game object, including versions. The caller
 * must first prove the answer belongs to the user and no other answer uses the
 * key, and must drain outstanding uploads before invoking this function. */
export async function deleteCardGameMedia(s3: S3Client, bucket: string, objectKey: string): Promise<void> {
  if (!objectKey.startsWith('public/cardgame/') || objectKey.includes('..')) throw new Error('Invalid card-game key')
  await deleteExactObject(s3, bucket, objectKey)
}

/** The caller must verify the NFT token is exclusively linked to this account. */
export async function deleteSoulMedia(s3: S3Client, bucket: string, objectKey: string): Promise<void> {
  if (!/^soul\/[0-9]+\/hero\.png$/.test(objectKey)) throw new Error('Invalid soul image key')
  await deleteExactObject(s3, bucket, objectKey)
}

async function deleteExactObject(s3: S3Client, bucket: string, objectKey: string): Promise<void> {
  let keyMarker: string | undefined
  let versionMarker: string | undefined
  do {
    const page: ListObjectVersionsCommandOutput = await s3.send(new ListObjectVersionsCommand({ Bucket: bucket, Prefix: objectKey, KeyMarker: keyMarker, VersionIdMarker: versionMarker }))
    const objects = [...(page.Versions ?? []), ...(page.DeleteMarkers ?? [])].filter(item => item.Key === objectKey).map(item => {
      if (!item.VersionId) throw new Error('Invalid version listing')
      return { Key: objectKey, VersionId: item.VersionId }
    })
    if (objects.length) {
      const result = await s3.send(new DeleteObjectsCommand({ Bucket: bucket, Delete: { Objects: objects, Quiet: true } }))
      if (result.Errors?.length) throw new Error('Card-game media deletion incomplete')
    }
    if (page.IsTruncated && !page.NextKeyMarker) throw new Error('Missing version pagination cursor')
    keyMarker = page.IsTruncated ? page.NextKeyMarker : undefined
    versionMarker = page.IsTruncated ? page.NextVersionIdMarker : undefined
  } while (keyMarker)
  let key: string | undefined
  let upload: string | undefined
  do {
    const page: ListMultipartUploadsCommandOutput = await s3.send(new ListMultipartUploadsCommand({ Bucket: bucket, Prefix: objectKey, KeyMarker: key, UploadIdMarker: upload }))
    for (const item of page.Uploads ?? []) {
      if (item.Key !== objectKey) continue
      if (!item.UploadId) throw new Error('Invalid multipart listing')
      await s3.send(new AbortMultipartUploadCommand({ Bucket: bucket, Key: objectKey, UploadId: item.UploadId }))
    }
    if (page.IsTruncated && !page.NextKeyMarker) throw new Error('Missing multipart pagination cursor')
    key = page.IsTruncated ? page.NextKeyMarker : undefined
    upload = page.IsTruncated ? page.NextUploadIdMarker : undefined
  } while (key)
  // Query all matching prefixes because keys with a shared prefix may sort
  // ahead of the exact key in a paginated response.
  keyMarker = undefined
  versionMarker = undefined
  do {
    const page: ListObjectVersionsCommandOutput = await s3.send(new ListObjectVersionsCommand({ Bucket: bucket, Prefix: objectKey, KeyMarker: keyMarker, VersionIdMarker: versionMarker }))
    if ([...(page.Versions ?? []), ...(page.DeleteMarkers ?? [])].some(item => item.Key === objectKey)) throw new Error('Card-game media versions remain')
    if (page.IsTruncated && !page.NextKeyMarker) throw new Error('Missing version pagination cursor')
    keyMarker = page.IsTruncated ? page.NextKeyMarker : undefined
    versionMarker = page.IsTruncated ? page.NextVersionIdMarker : undefined
  } while (keyMarker)
  key = undefined
  upload = undefined
  do {
    const page: ListMultipartUploadsCommandOutput = await s3.send(new ListMultipartUploadsCommand({ Bucket: bucket, Prefix: objectKey, KeyMarker: key, UploadIdMarker: upload }))
    if ((page.Uploads ?? []).some(item => item.Key === objectKey)) throw new Error('Card-game multipart uploads remain')
    if (page.IsTruncated && !page.NextKeyMarker) throw new Error('Missing multipart pagination cursor')
    key = page.IsTruncated ? page.NextKeyMarker : undefined
    upload = page.IsTruncated ? page.NextUploadIdMarker : undefined
  } while (key)
}
