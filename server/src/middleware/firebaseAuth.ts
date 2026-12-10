import { Request, Response, NextFunction } from 'express'
import admin from 'firebase-admin'
import { config } from '../config'
import { usageContext } from '../services/usageLog'

const serviceAccount = JSON.parse(config.FIREBASE_SERVICE_ACCOUNT_JSON)

if (!admin.apps.length) {
  admin.initializeApp({
    credential: admin.credential.cert(serviceAccount as admin.ServiceAccount),
  })
}

export const db = admin.firestore()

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
    let marker: FirebaseFirestore.DocumentSnapshot
    try {
      marker = await db.collection('accountDeletionMarkers').doc(decoded.uid).get()
    } catch {
      res.status(503).json({ error: 'Account status unavailable' })
      return
    }
    if (marker.exists) {
      res.status(403).json({ error: 'Account deletion in progress' })
      return
    }
    ;(req as any).uid = decoded.uid
    // The full decoded token, so a route that needs verified profile claims
    // (name, picture) can attribute content without trusting the request body.
    ;(req as any).token = decoded
    usageContext.run({ uid: decoded.uid, route: req.baseUrl + req.path }, next)
  } catch {
    res.status(401).json({ error: 'Invalid or expired token' })
  }
}
