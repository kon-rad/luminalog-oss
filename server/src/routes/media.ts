import { Router, Request, Response } from 'express'
import { randomUUID } from 'crypto'
import { PutObjectCommand, GetObjectCommand, DeleteObjectCommand } from '@aws-sdk/client-s3'
import { getSignedUrl } from '@aws-sdk/s3-request-presigner'
import { db, firebaseAuth } from '../middleware/firebaseAuth'
import { config } from '../config'
import { s3 } from '../services/s3'

const ALLOWED_KINDS = new Set(['image', 'video', 'audio'])

/** Canonical media contract — see docs/transcription-pipeline.md. */
interface UploadFileRequest {
  kind: string
  ext: string
  contentType: string
  bytes?: number
  journalId: string
  /** Optional client-supplied stable key (upload-retry reuse). Must live under
   *  the caller's own `users/<uid>/` prefix or the request is rejected (403). */
  s3Key?: string
}

/** Sanitize a path component so a client can never escape its own prefix. */
const sanitize = (value: string) => value.replace(/[^a-zA-Z0-9_-]/g, '').slice(0, 128)

export const mediaRouter = Router()

export async function uploadUrlsHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const { files } = req.body as { files?: UploadFileRequest[] }
  if (!Array.isArray(files) || files.length === 0) {
    res.status(400).json({ error: 'Missing files array' }); return
  }
  for (const file of files) {
    if (!ALLOWED_KINDS.has(file.kind)) { res.status(400).json({ error: `Invalid kind: ${file.kind}` }); return }
    if (!file.journalId || !file.ext || !file.contentType) {
      res.status(400).json({ error: 'Each file requires kind, ext, contentType, journalId' }); return
    }
  }

  // The server owns key generation so a client can only ever write under its
  // own `users/<uid>/…` prefix. A client MAY supply a stable s3Key (to reuse the
  // same object across upload retries) as long as it lives under that prefix.
  const prefix = `users/${uid}/`
  try {
    const result = await Promise.all(
      files.map(async ({ kind, ext, contentType, journalId, s3Key }) => {
        let key: string
        if (typeof s3Key === 'string' && s3Key.length > 0) {
          if (!s3Key.startsWith(prefix)) {
            throw { httpStatus: 403, message: 'Cannot write keys outside your own namespace' }
          }
          key = s3Key
        } else {
          const cleanExt = sanitize(ext).toLowerCase() || 'bin'
          // Shape: users/<uid>/journals/<journalId>/<kind>-<uuid>.<ext>
          key = `users/${uid}/journals/${sanitize(journalId)}/${kind}-${randomUUID()}.${cleanExt}`
        }
        const uploadUrl = await getSignedUrl(
          s3,
          new PutObjectCommand({ Bucket: config.AWS_S3_BUCKET, Key: key, ContentType: contentType }),
          { expiresIn: 3600 },
        )
        return { s3Key: key, uploadUrl }
      }),
    )
    // The URLs are minted before this transaction, but are not returned until
    // issuance is serialized with creation of the account deletion marker.
    // The lease write makes Firestore retry if marker creation races this read.
    const marker = db.collection('accountDeletionMarkers').doc(uid)
    const lease = db.collection('accountUploadLeases').doc(uid)
    const permitted = await db.runTransaction(async tx => {
      const snapshot = await tx.get(marker)
      if (snapshot.exists) return false
      tx.set(lease, { lastIssuedAt: Date.now() }, { merge: true })
      return true
    })
    if (!permitted) { res.status(403).json({ error: 'Account deletion in progress' }); return }
    res.json({ files: result })
  } catch (err) {
    if ((err as any)?.httpStatus === 403) {
      res.status(403).json({ error: (err as any).message ?? 'Forbidden' }); return
    }
    console.error('[media/upload-urls]', err)
    res.status(500).json({ error: 'Failed to generate upload URLs' })
  }
}

mediaRouter.post('/upload-urls', firebaseAuth, uploadUrlsHandler)

mediaRouter.post('/view-urls', firebaseAuth, async (req: Request, res: Response) => {
  const uid = (req as any).uid as string
  const { s3Keys } = req.body as { s3Keys?: string[] }
  if (!Array.isArray(s3Keys) || s3Keys.length === 0) {
    res.status(400).json({ error: 'Missing s3Keys array' }); return
  }
  // Authorization: a caller may only resolve keys under its own prefix.
  const prefix = `users/${uid}/`
  if (!s3Keys.every(key => typeof key === 'string' && key.startsWith(prefix))) {
    res.status(403).json({ error: 'Cannot access keys outside your own namespace' }); return
  }

  try {
    const urls = await Promise.all(
      s3Keys.map(async s3Key => {
        const viewUrl = await getSignedUrl(
          s3,
          new GetObjectCommand({ Bucket: config.AWS_S3_BUCKET, Key: s3Key }),
          { expiresIn: 3600 },
        )
        return { s3Key, viewUrl }
      }),
    )
    res.json({ urls })
  } catch (err) {
    console.error('[media/view-urls]', err)
    res.status(500).json({ error: 'Failed to generate view URLs' })
  }
})


export async function removeRecordingHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as Request & { uid: string }).uid
  const key = req.body?.s3Key
  const prefix = `users/${uid}/`
  if (typeof key !== 'string' || !key.startsWith(prefix)) {
    res.status(403).json({ error: 'Invalid recording key' })
    return
  }
  const path = key.substring(prefix.length)
  const isCallAudio = /^journals\/[a-zA-Z0-9_-]+\/audio-[a-zA-Z0-9_-]+\.m4a$/.test(path)
  const isLegacyCallAudio = /^voice(?:-staging)?\/[a-zA-Z0-9_-]+\.wav$/.test(path)
  if (!isCallAudio && !isLegacyCallAudio) {
    res.status(400).json({ error: 'Invalid recording key' })
    return
  }
  try {
    await s3.send(new DeleteObjectCommand({ Bucket: config.AWS_S3_BUCKET, Key: key }))
    res.status(200).json({ removed: true })
  } catch {
    res.status(503).json({ error: 'Recording could not be removed' })
  }
}

mediaRouter.post('/remove-recording', firebaseAuth, removeRecordingHandler)
