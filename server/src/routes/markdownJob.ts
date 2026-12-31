import { Router, json, type ErrorRequestHandler } from 'express'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { journalPool } from '../db/journalDb'
import { SqlCatalogStore } from '../services/vault/catalogStore'
import { config } from '../config'
import { s3 } from '../services/s3'
import { decodeDataKey } from '../services/vault/migrationRunner/dataKey'
import { MarkdownJobs, copyWork, eligible } from '../services/vault/markdownJob'

export const markdownJobRouter = Router()
const jobs = new MarkdownJobs(async (uid,key,view) => {
  const pool = journalPool()
  if (!pool) throw Error()
  await copyWork(new SqlCatalogStore(pool),s3,config.AWS_S3_BUCKET)(uid,key,view)
})
markdownJobRouter.use(firebaseAuth)
async function account(uid:string) {
  const pool = journalPool()
  if (!pool) throw Error()
  const a = await new SqlCatalogStore(pool).getAccount(uid)
  if (!a || a.backend !== 'vault' || a.storageKind !== 'argo_s3' || a.fileMode ||
      a.documentFormat || a.writesPaused) return null
  return a
}

markdownJobRouter.get('/', async (req,res) => {
  res.setHeader('cache-control','no-store')
  const uid:string = (req as any).uid
  try {
    const status = jobs.status(uid)
    if (status.state === 'running') return void res.json(status)
    const a = await account(uid)
    if (!a || (status.state === 'idle' && !await eligible(s3,config.AWS_S3_BUCKET,uid,a.storageGeneration)))
      return void res.json({state:'unavailable'})
    if ('revision' in status && status.revision && status.revision !== a.headRevision)
      return void res.json({state:'stale'})
    res.json(status)
  } catch { res.sendStatus(503) }
})
markdownJobRouter.post('/', json({limit:1024}), async (req,res) => {
  res.setHeader('cache-control','no-store')
  const uid:string = (req as any).uid
  const key = decodeDataKey(req.body?.dataKey)
  req.body = undefined
  if (!key) return void res.sendStatus(400)
  let submitted = false
  try {
    const a = await account(uid)
    if (!a || !await eligible(s3,config.AWS_S3_BUCKET,uid,a.storageGeneration))
      return void res.sendStatus(403)
    const prior = jobs.status(uid)
    if ('revision' in prior && prior.revision === a.headRevision &&
        (prior.state === 'prepared' || prior.state === 'partial')) return void res.json(prior)
    const view = jobs.start(uid,key)
    submitted = true
    if (!view) return void res.sendStatus(503)
    res.status(202).json(view)
  } catch {
    res.sendStatus(503)
  } finally {
    if (!submitted) key.fill(0)
  }
})
const reject: ErrorRequestHandler = (_error,_req,res,_next) => {
  if (!res.headersSent) res.sendStatus(400)
}
markdownJobRouter.use(reject)
