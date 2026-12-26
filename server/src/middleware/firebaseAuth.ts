import { Request, Response, NextFunction } from 'express'
import admin from 'firebase-admin'
import { config } from '../config'
import { usageContext, usageFieldsFromHeaders, setUsageRecorder } from '../services/usageLog'
import { mode, settle } from '../services/credits/ledger'
import { isAccountDeleted } from '../services/deletedAccounts'

const serviceAccount = JSON.parse(config.FIREBASE_SERVICE_ACCOUNT_JSON)

if (!admin.apps.length) {
  admin.initializeApp({
    credential: admin.credential.cert(serviceAccount as admin.ServiceAccount),
  })
}

export const db = admin.firestore()

// Every metered provider call also becomes a durable usage record. The write is
// started here and never awaited by the request: recordUsage catches its own errors.
setUsageRecorder(record => {
  if (mode() === 'off') return
  const write = settle(record).catch(() => { console.error('[billing] usage persistence failed') })
  record.context.writes?.push(write)
})

export async function firebaseAuth(
  req: Request,
  res: Response,
  next: NextFunction,
): Promise<void> {
  const authHeader = req.headers.authorization
  if (!authHeader?.startsWith('Bearer ')) {
    res.status(401).json({ error: 'Missing authorization header' })
    return
  }
  const token = authHeader.slice(7)
  try {
    const decoded = await admin.auth().verifyIdToken(token)
    // Tokens outlive a deleted user by up to an hour; this is an in-memory check, not a read.
    if (isAccountDeleted(decoded.uid)) { res.status(401).json({ error: 'Invalid or expired token' }); return }
    ;(req as any).uid = decoded.uid
    // The full decoded token, so a route that needs verified profile claims
    // (name, picture) can attribute content without trusting the request body.
    ;(req as any).token = decoded
    usageContext.run({ uid: decoded.uid, route: req.baseUrl + req.path, ...usageFieldsFromHeaders(req.headers) }, next)
  } catch {
    res.status(401).json({ error: 'Invalid or expired token' })
  }
}
