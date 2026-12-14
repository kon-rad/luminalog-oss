import { Router, Request, Response, RequestHandler } from 'express'
import type { S3Client } from '@aws-sdk/client-s3'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { config } from '../config'
import { s3 } from '../services/s3'
import { VaultObjectError, createVaultObjectUrls } from '../services/vault/objectUrls'

/**
 * POST /object-urls: signed URLs for the caller's own vault objects.
 *
 * The router is exported unmounted; the vault API mounts it under `/v1/vault`.
 * The owner is the authenticated uid. Nothing in the body can change it.
 */

export interface VaultObjectUrlsDeps {
  client?: S3Client
  bucket?: string
  /**
   * Optional gate run before anything is signed, for the storage generation
   * and write fencing checks that need the catalog. Throw
   * `{ httpStatus, message }` to refuse the request with `{ "error": message }`,
   * or `{ httpStatus, body }` to choose the whole JSON body. httpStatus may be
   * any 4xx or 5xx, for example 503 when the catalog cannot be reached.
   */
  authorize?: (uid: string, storageGeneration: number | undefined, req: Request) => void | Promise<void>
}

function readStorageGeneration(value: unknown): number | undefined {
  if (value === undefined || value === null) return undefined
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 1) {
    throw new VaultObjectError('invalid_request', 'storageGeneration must be a positive integer')
  }
  return value
}

export function createVaultObjectUrlsHandler(deps: VaultObjectUrlsDeps = {}): RequestHandler {
  return async (req: Request, res: Response): Promise<void> => {
    const uid = (req as any).uid as string
    const body = (req.body ?? {}) as { storageGeneration?: unknown; objects?: unknown }
    try {
      const storageGeneration = readStorageGeneration(body.storageGeneration)
      if (deps.authorize) await deps.authorize(uid, storageGeneration, req)
      const objects = await createVaultObjectUrls(uid, body.objects, {
        client: deps.client ?? s3,
        bucket: deps.bucket ?? config.AWS_S3_BUCKET,
      })
      res.json({ objects })
    } catch (err) {
      if (err instanceof VaultObjectError) {
        res.status(err.httpStatus).json({
          error: err.message,
          code: err.code,
          ...(err.index === undefined ? {} : { index: err.index }),
        })
        return
      }
      const status = (err as any)?.httpStatus
      if (typeof status === 'number' && Number.isInteger(status) && status >= 400 && status < 600) {
        const body = (err as any).body
        res.status(status).json(
          typeof body === 'object' && body !== null
            ? body
            : { error: (err as any).message ?? 'Request refused' },
        )
        return
      }
      console.error('[vault/object-urls]', err)
      res.status(500).json({ error: 'Failed to generate object URLs' })
    }
  }
}

export function createVaultObjectsRouter(deps: VaultObjectUrlsDeps = {}): Router {
  const router = Router()
  router.post('/object-urls', firebaseAuth, createVaultObjectUrlsHandler(deps))
  return router
}

export const vaultObjectUrlsHandler = createVaultObjectUrlsHandler()
export const vaultObjectsRouter = createVaultObjectsRouter()
