import { Request, Response, NextFunction, RequestHandler } from 'express'
import { db } from './firebaseAuth'
import { config } from '../config'
import { mode, wallet, release } from '../services/credits/ledger'
import { requirePro, resolveEntitlement, fetchRevenueCatEntitlement, type RevenueCatLookup, type PaidPeriod } from './requirePro'
import { aiSelection } from '../services/aiSelection'
import { usageContext, usageFieldsFromHeaders } from '../services/usageLog'
import { ensureCurrentPeriod, legacyUsedTodayMicroUsd, type CreditAccount } from '../services/credits/accounts'
import {
  billableFeatureSpec, backgroundReserveMicroUsd, creditsFromMicroUsd, microUsdFromCredits, upgradeTierFor,
  type PaidTier, type Tier,
} from '../services/credits/catalog'

// The API authenticates before installing a per-request usage context.
// Shadow records costs without charging. Existing access rules apply until activation.
export const CREDITS_CAPABILITY = 'credits'
const DEFAULT_LEGACY_DAILY_CAP_CREDITS = 200

export interface CreditsGateOptions {
  /** Short stable name recorded on usage documents and shown in the usage list. */
  feature: string
  /**
   * False where the hosted call always runs on Argo's key (speech recognition,
   * handwriting, embeddings), so a caller's own key does not change who pays.
   * Default true.
   */
  ownKey?: boolean
  /**
   * `subscription` for a route that makes no provider call of its own, such as
   * polling a finished job: the caller must be subscribed, the balance is not
   * checked. Default `balance`.
   */
  check?: 'balance' | 'subscription'
}

export interface CreditsGateDeps {
  database?: FirebaseFirestore.Firestore
  lookup?: RevenueCatLookup
  now?: () => number
}

export type CreditsRefusal = 'pro_required' | 'allowance_exhausted' | 'allowance_reserved'

/** True when the client declared that it understands the allowance error codes. */
export function clientUnderstandsCredits(req: Request): boolean {
  const raw = req.headers?.['x-argo-capabilities']
  const value = Array.isArray(raw) ? raw.join(',') : raw
  if (typeof value !== 'string') return false
  return value.split(/[,\s]+/).some(part => part.trim().toLowerCase() === CREDITS_CAPABILITY)
}

function legacyDailyCapMicroUsd(): number {
  const credits = (config as { CREDITS_LEGACY_DAILY_CAP_CREDITS?: number }).CREDITS_LEGACY_DAILY_CAP_CREDITS
  return microUsdFromCredits(typeof credits === 'number' && Number.isFinite(credits) && credits >= 0
    ? credits : DEFAULT_LEGACY_DAILY_CAP_CREDITS)
}

function refuse(
  req: Request, res: Response, capable: boolean, error: CreditsRefusal,
  detail: { tier: Tier; remainingMicroUsd: number; resetsAtMs: number | null },
): void {
  console.log(JSON.stringify({
    event: 'credits_refused', uid: (req as any).uid, route: req.baseUrl + req.path,
    error, tier: detail.tier, capable,
  }))
  // An older build only ever sees the body it already handles.
  if (!capable) {
    res.status(402).json({ error: 'pro_required' })
    return
  }
  res.status(402).json({
    error,
    tier: detail.tier,
    remainingCredits: creditsFromMicroUsd(Math.max(0, detail.remainingMicroUsd)),
    resetsAtMs: detail.resetsAtMs,
    upgradeTier: upgradeTierFor(detail.tier),
  })
}

/**
 * `deps` is injected for tests, with defaults bound to the live services, in
 * the same way as `requirePro`.
 */
export async function runCreditsGate(
  req: Request,
  res: Response,
  next: NextFunction,
  options: CreditsGateOptions,
  deps: CreditsGateDeps = {},
): Promise<void> {
  const uid = (req as any).uid as string | undefined
  if (!uid) {
    res.status(401).json({ error: 'Missing authenticated user' })
    return
  }
  const database = deps.database ?? db
  const lookup = deps.lookup ?? fetchRevenueCatEntitlement
  const nowMs = (deps.now ?? Date.now)()
  const context = usageContext.getStore()
  const origin = req.headers?.['x-argo-ai-origin'] === undefined ? billableFeatureSpec(options.feature)?.defaultOrigin ?? 'user' : context?.origin ?? usageFieldsFromHeaders(req.headers).origin
  const capable = clientUnderstandsCredits(req)

  // 1. The caller's own key pays for the call.
  if (options.ownKey !== false && aiSelection.getStore()?.key) {
    if (context) Object.assign(context, { feature: options.feature, payer: 'user_key', charge: false })
    next()
    return
  }

  if (context) Object.assign(context, {feature:options.feature, payer:'argo', origin})
  if (!deps.database && mode() !== 'live') {
    return void await requirePro(req,res,next)
  }
  // 2. Subscription.
  let entitlement: { isPro: boolean; tier: Tier; period?: PaidPeriod }
  try {
    entitlement = await resolveEntitlement(uid, database, lookup, !deps.database)
  } catch (e) {
    console.error('[requireCredits] entitlement read failed', e)
    res.status(500).json({ error: 'Entitlement check failed' })
    return
  }
  if (!deps.database) {
    if (!context) { res.status(503).json({error:'Billing context unavailable'}); return }
    if (options.check === 'subscription') { next(); return }
    try {
      const balance = await wallet(uid, entitlement.period, {
        feature:options.feature, background:origin==='background', operation:context.operationId,
      })
      if (balance.legacy) { next(); return }
      const id = balance.hold
      if (!id) {
        const code = origin==='background' && balance.remainingCredits>0 ? 'allowance_reserved'
          : balance.tier==='free' && !balance.allowanceCredits ? 'pro_required' : 'allowance_exhausted'
        refuse(req,res,capable,code,{tier:balance.tier,remainingMicroUsd:microUsdFromCredits(balance.remainingCredits),resetsAtMs:balance.resetsAtMs})
        return
      }
      Object.assign(context,{hold:id, writes:[], charge:true, tier:balance.tier})
      res.once('close', () => {
        // Entry map jobs can continue after returning their ticket.
        if (options.feature==='entry_map' && res.statusCode===202) return
        void Promise.all(context.writes ?? []).then(()=>release(uid,id))
          .catch(()=>console.error('[billing] pending hold release'))
      })
      next()
    } catch (error) {
      if ((error as {code?:string}).code==='23505') res.status(409).json({error:'Duplicate operation'})
      else res.status(503).json({error:'Billing unavailable'})
    }
    return
  }
  if (!entitlement.isPro || entitlement.tier === 'free') {
    refuse(req, res, capable, 'pro_required', { tier: 'free', remainingMicroUsd: 0, resetsAtMs: null })
    return
  }
  const tier: PaidTier = entitlement.tier
  if (context) Object.assign(context, { feature: options.feature, payer: 'argo', tier, charge: true })
  if (options.check === 'subscription') {
    next()
    return
  }

  // 3. Allowance. A failed account read lets the call through: a Firestore
  // problem must not take hosted AI away from someone who is paying for it.
  let account: CreditAccount
  try {
    account = await ensureCurrentPeriod(uid, tier, nowMs, database)
  } catch (e) {
    console.error('[requireCredits] account read failed, allowing the call', e)
    next()
    return
  }

  const remaining = account.allowanceMicroUsd - account.usedMicroUsd
  const detail = { tier: account.tier, remainingMicroUsd: remaining, resetsAtMs: account.periodEndMs }

  if (remaining <= 0) {
    if (capable) {
      refuse(req, res, capable, 'allowance_exhausted', detail)
      return
    }
    // Older build with nothing left: keep it working up to the daily cap.
    if (legacyUsedTodayMicroUsd(account, nowMs) >= legacyDailyCapMicroUsd()) {
      refuse(req, res, capable, 'pro_required', detail)
      return
    }
    if (context) context.legacy = true
    next()
    return
  }

  if (capable && origin === 'background' && remaining <= backgroundReserveMicroUsd(account.allowanceMicroUsd)) {
    refuse(req, res, capable, 'allowance_reserved', detail)
    return
  }

  next()
}

/**
 * The gate for one route. The returned function is named `requireCredits`, so
 * route-stack tests can find it the same way they find `firebaseAuth`.
 */
export function creditsGate(options: CreditsGateOptions): RequestHandler {
  return function requireCredits(req: Request, res: Response, next: NextFunction): void {
    void runCreditsGate(req, res, next, options).catch((e) => {
      console.error('[requireCredits] unexpected failure', e)
      if (!res.headersSent) res.status(500).json({ error: 'Entitlement check failed' })
    })
  }
}
