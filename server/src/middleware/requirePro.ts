import { Request, Response, NextFunction } from 'express'
import admin from 'firebase-admin'
import { db } from './firebaseAuth'
import { config, enforceProEnabled } from '../config'
import { computeEntitlement, PRO_ENTITLEMENT_ID } from '../routes/revenuecat'
import { PRO_PLUS_ENTITLEMENT, isPaidTier, type PaidTier, type Tier } from '../services/credits/catalog'

// ---------------------------------------------------------------------------
// requirePro: the entitlement lookup behind the paywall (design §1,
// docs/superpowers/specs/2026-08-23-cross-platform-subscription-design.md).
//
// The hosted AI routes are gated by `requireCredits` (middleware/requireCredits.ts),
// which reuses `resolveEntitlement` below and then checks the monthly allowance.
// The `requirePro` middleware itself is no longer mounted on any route, and
// ENFORCE_PRO no longer decides anything there; both are kept for now.
//
// `requirePro` returns 402 for callers without an active `pro` entitlement.
//
// GATED by the OPTIONAL config flag ENFORCE_PRO (default OFF), exactly like
// requireAiConsent. While the flag is OFF, the production default, this is a
// pure no-op pass-through. It flips ON only after the would-have-blocked rate is
// confirmed near zero for the shipped iOS clients, which hit these same routes.
// Assumes an upstream auth middleware has already set `(req as any).uid`.
//
// Truth model: Firestore is the fast cache (kept current by the RevenueCat
// webhook), RevenueCat itself is the backstop. When Firestore says not-Pro we
// ask RevenueCat directly before rejecting, so a dropped webhook self-corrects
// on the user's next AI action instead of becoming a support ticket. That same
// fallback is what closes the post-checkout race on web: the SDK completes the
// purchase in-page moments before the webhook lands.
// ---------------------------------------------------------------------------

/** Looks up a uid's live `pro` entitlement at RevenueCat. `null` = no active record. */
export interface PaidPeriod {
  preCatalog?: boolean
  productId?: string
  purchasedAtMs?: number
  proExpiresAtMs: number
}

export type RevenueCatLookup = (
  uid: string,
) => Promise<PaidPeriod & { source: string; tier?: PaidTier } | null>

// RevenueCat reports a non-expiring (lifetime/promotional) entitlement as a null
// `expires_date`. computeEntitlement compares a number, so those are stored as a
// far-future stamp. A later revocation still arrives by webhook and overwrites it.
const NON_EXPIRING_MS = Date.UTC(2099, 0, 1)

/**
 * Fetch the caller's `pro` entitlement straight from the RevenueCat REST API.
 *
 * Returns null when no REST key is configured, so a forgotten
 * `REVENUECAT_REST_API_KEY` degrades this guard to Firestore-only rather than
 * to an outage.
 */
export async function fetchRevenueCatEntitlement(
  uid: string,
): Promise<PaidPeriod & { source: string; tier?: PaidTier } | null> {
  const key = config.REVENUECAT_REST_API_KEY
  if (!key) return null

  const res = await fetch(
    `https://api.revenuecat.com/v1/subscribers/${encodeURIComponent(uid)}`,
    { headers: { Authorization: `Bearer ${key}`, Accept: 'application/json' } },
  )
  if (!res.ok) {
    console.warn('[requirePro] revenuecat lookup failed', JSON.stringify({ uid, status: res.status }))
    return null
  }

  const subscriber = ((await res.json()) as any)?.subscriber
  const ent = subscriber?.entitlements?.[PRO_ENTITLEMENT_ID]
  if (!ent) return null

  const proExpiresAtMs =
    ent.expires_date == null ? NON_EXPIRING_MS : Date.parse(ent.expires_date)
  if (!Number.isFinite(proExpiresAtMs)) return null

  // The REST payload carries the store on the subscription, not the entitlement.
  // Its values (`app_store`, `play_store`, `stripe`, `rc_billing`, `promotional`)
  // are already the lowercase form the webhook's sourceFromStore() normalizes to.
  const productId = ent.product_identifier
  const subscription = productId ? subscriber?.subscriptions?.[productId] : undefined
  const store = subscription?.store
  if (typeof subscription?.is_sandbox === 'boolean' &&
      subscription.is_sandbox !== (process.env.ARGO_AI_STORE_ENV === 'SANDBOX')) return null
  const purchasedAtMs = Date.parse(ent.purchase_date ?? subscription?.purchase_date)
  // Pro Plus products unlock both entitlements; an active `pro_plus` decides the tier.
  const plus = subscriber?.entitlements?.[PRO_PLUS_ENTITLEMENT]
  const plusExpiresAtMs = !plus ? NaN : plus.expires_date == null ? NON_EXPIRING_MS : Date.parse(plus.expires_date)
  return {
    proExpiresAtMs,
    ...(typeof productId === 'string' ? {productId} : {}),
    ...(Number.isFinite(purchasedAtMs) ? {purchasedAtMs} : {}),
    source: typeof store === 'string' ? store.toLowerCase() : 'unknown',
    tier: plusExpiresAtMs > Date.now() ? 'pro_plus' : 'pro',
  }
}

/**
 * The caller's subscription, from Firestore with RevenueCat as the backstop.
 *
 * Firestore is read first. When it says not subscribed, RevenueCat is asked
 * before giving up, and a live entitlement is written through so the next
 * request takes the fast path. A RevenueCat failure leaves the answer at "not
 * subscribed" and never throws. Only a failed Firestore read throws.
 *
 * Shared by `requirePro` and the credits gate (`requireCredits`).
 */
export async function resolveEntitlement(
  uid: string,
  database: FirebaseFirestore.Firestore = db,
  lookup: RevenueCatLookup = fetchRevenueCatEntitlement,
  includePeriod = false,
): Promise<{ isPro: boolean; tier: Tier; period?: PaidPeriod }> {
  const userRef = database.collection('users').doc(uid)
  const snap = await userRef.get()
  const data = snap.exists ? (snap.data() as any) : undefined
  if (computeEntitlement(data, Date.now()).isPro) {
    // An entitlement written before tiers existed has no `tier`: it is Pro.
    const tier = data?.entitlement?.tier
    if (!includePeriod) return { isPro: true, tier: isPaidTier(tier) ? tier : 'pro' }
    const cached = data.entitlement
    if (cached.productId && Number.isSafeInteger(cached.purchasedAtMs)) {
      return { isPro:true, tier:isPaidTier(tier) ? tier : 'pro', period:cached }
    }
    // Old entitlement mirrors have no SKU. Resolve once from the store.
    // A generic Pro flag must never become an unlimited AI entitlement.
    const verified = await lookup(uid).catch(() => null)
    if (!verified?.productId || verified.proExpiresAtMs <= Date.now()) {
      // An existing pre-catalog receipt still covers its original paid period
      // during a provider outage. Never extend it or infer a new allowance.
      if (!verified && !cached.productId && cached.proExpiresAtMs < NON_EXPIRING_MS) {
        return {isPro:true,tier:'pro',period:{proExpiresAtMs:cached.proExpiresAtMs,preCatalog:true}}
      }
      return {isPro:false,tier:'free',period:{proExpiresAtMs:0}}
    }
    await database.runTransaction(async tx => {
      const current = (await tx.get(userRef)).data()?.entitlement
      if (current?.proExpiresAtMs === cached.proExpiresAtMs && !current.productId) {
        tx.set(userRef,{entitlement:verified},{merge:true})
      }
    })
    return {isPro:true,tier:verified.tier ?? 'pro',period:verified}
  }

  // Firestore says no. Ask RevenueCat before rejecting, and write through so the
  // next request takes the fast path. Any failure here leaves us exactly where
  // we already were (not-Pro), so it must never turn into a 500.
  try {
    const live = await lookup(uid)
    if (live && computeEntitlement({ entitlement: live }, Date.now()).isPro) {
      const tier: PaidTier = isPaidTier(live.tier) ? live.tier : 'pro'
      await userRef.set(
        {
          entitlement: {
            proExpiresAtMs: live.proExpiresAtMs,
            source: live.source,
            ...(live.productId ? {productId:live.productId,purchasedAtMs:live.purchasedAtMs ?? null} : {}),
            tier,
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
        },
        { merge: true },
      )
      console.log('[requirePro] self-healed entitlement', JSON.stringify({ uid, source: live.source, tier }))
      return { isPro: true, tier, ...(includePeriod ? {period:live} : {}) }
    }
  } catch (e) {
    console.error('[requirePro] revenuecat self-heal failed', e)
  }
  return { isPro: false, tier: 'free', ...(includePeriod && data?.entitlement?.proExpiresAtMs ? {period:data.entitlement} : {}) }
}

/**
 * `database` and `lookup` are injected for testability with defaults bound to
 * the live services, matching revenueCatWebhookHandler's convention. Express
 * only ever passes three arguments, so the defaults apply in production.
 */
export async function requirePro(
  req: Request,
  res: Response,
  next: NextFunction,
  database: FirebaseFirestore.Firestore = db,
  lookup: RevenueCatLookup = fetchRevenueCatEntitlement,
): Promise<void> {
  // Flag OFF (default): no-op, behavior is identical to not having this guard.
  if (!enforceProEnabled()) {
    next()
    return
  }

  const uid = (req as any).uid as string | undefined
  if (!uid) {
    res.status(401).json({ error: 'Missing authenticated user' })
    return
  }

  let entitlement: { isPro: boolean }
  try {
    entitlement = await resolveEntitlement(uid, database, lookup)
  } catch (e) {
    console.error('[requirePro] entitlement read failed', e)
    res.status(500).json({ error: 'Entitlement check failed' })
    return
  }

  if (entitlement.isPro) {
    next()
    return
  }

  res.status(402).json({ error: 'pro_required' })
}
