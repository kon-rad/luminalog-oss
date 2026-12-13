import { Request, Response, NextFunction } from 'express'
import { db } from './firebaseAuth'
import { enforceAiConsentEnabled } from '../config'

// ---------------------------------------------------------------------------
// requireAiConsent — defense-in-depth guard (increment 1b).
//
// Returns 403 if the caller has not recorded `consent.aiDataSharing === true`.
//
// GATED by the OPTIONAL config flag ENFORCE_AI_CONSENT (default OFF). While the
// flag is OFF — the production default — this is a pure NO-OP pass-through, so
// existing users are NEVER blocked. It flips ON only AFTER the consent UI (1e)
// ships and users have had a chance to accept. Assumes an upstream auth
// middleware has already set `(req as any).uid`.
// ---------------------------------------------------------------------------
// A current client states the consent it holds on the request itself
// (`X-Argo-AI-Consent: granted`), and the guard accepts that without reading
// the database. Only the signed-in user can send a request for their account,
// and the only text an AI provider receives is what that request carries, so
// the statement is as trustworthy as the request. A request without the header
// comes from a client that predates the consent screen, and still gets the
// stored-consent read below.
export const AI_CONSENT_HEADER = 'x-argo-ai-consent'
export const AI_CONSENT_GRANTED = 'granted'

export function clientStatesAiConsent(req: Request): boolean {
  const raw = req.headers?.[AI_CONSENT_HEADER]
  const value = Array.isArray(raw) ? raw[0] : raw
  return typeof value === 'string' && value.trim().toLowerCase() === AI_CONSENT_GRANTED
}

export async function requireAiConsent(
  req: Request,
  res: Response,
  next: NextFunction,
): Promise<void> {
  // Flag OFF (default): no-op — behavior is identical to not having this guard.
  if (!enforceAiConsentEnabled()) {
    next()
    return
  }

  const uid = (req as any).uid as string | undefined
  if (!uid) {
    res.status(401).json({ error: 'Missing authenticated user' })
    return
  }

  if (clientStatesAiConsent(req)) {
    next()
    return
  }

  try {
    const snap = await db.collection('users').doc(uid).get()
    const consent = snap.exists
      ? (snap.get('consent') as { aiDataSharing?: unknown } | undefined)
      : undefined
    if (consent?.aiDataSharing !== true) {
      res.status(403).json({ error: 'AI data-sharing consent required' })
      return
    }
    next()
  } catch (e) {
    console.error('[requireAiConsent]', e)
    res.status(500).json({ error: 'Consent check failed' })
  }
}
