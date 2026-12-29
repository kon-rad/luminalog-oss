import { Router, Request, Response } from 'express'
import admin from 'firebase-admin'
import { db, firebaseAuth } from '../middleware/firebaseAuth'
import { config } from '../config'
import { capturePostHog, SERVER_EVENTS, type ServerEventName } from '../services/posthog'
import { grant, mode, plans, packs } from '../services/credits/ledger'
import { applyGrant, type GrantReason } from '../services/credits/accounts'
import { isPaidTier, tierFromEntitlementIds } from '../services/credits/catalog'

export const revenueCatRouter = Router()

// Canonical product → credits map. Source of truth: docs/PRICING.md §7.
// Mirrors iOS CreditPack.creditsPerProduct; keep both in sync.
const CREDITS_PER_PRODUCT: Record<string, number> = {
  'com.luminalog.credits.5': 5,
  'com.luminalog.credits.10': 10,
  'com.luminalog.credits.20': 20,
  'com.luminalog.credits.50': 50,
}

/** Credits awarded for a product id, or null if it is not a credit pack. */
export function creditsForProduct(productId: string | undefined): number | null {
  if (!productId) return null
  return CREDITS_PER_PRODUCT[productId] ?? null
}

export const PRO_ENTITLEMENT_ID = 'pro'

// RevenueCat subscription lifecycle event types that carry the current expiry.
const SUBSCRIPTION_EVENT_TYPES = new Set([
  'INITIAL_PURCHASE', 'RENEWAL', 'PRODUCT_CHANGE', 'UNCANCELLATION',
  'CANCELLATION', 'EXPIRATION', 'SUBSCRIPTION_EXTENDED',
])

// RevenueCat `store` -> our `entitlement.source` label.
function sourceFromStore(store: unknown): string {
  switch (store) {
    case 'APP_STORE':
    case 'MAC_APP_STORE': return 'app_store'
    case 'PLAY_STORE': return 'play_store'
    case 'STRIPE': return 'stripe'
    case 'RC_BILLING': return 'rc_billing'
    case 'PROMOTIONAL': return 'promotional'
    default: return typeof store === 'string' ? store.toLowerCase() : 'unknown'
  }
}

/**
 * RevenueCat event type to analytics event name. An explicit map rather than a
 * passthrough: the webhook receives many event types (transfers, billing
 * issues, test pings) and forwarding all of them fills the analytics project
 * with rows nobody reads, which is how an analytics project stops being used.
 *
 * Note this deliberately does NOT reuse SUBSCRIPTION_EVENT_TYPES: trials are
 * analytics-relevant but carry no entitlement expiry, so the two lists differ.
 */
const POSTHOG_EVENT_FOR_RC_TYPE: Record<string, ServerEventName> = {
  INITIAL_PURCHASE: SERVER_EVENTS.SUBSCRIPTION_STARTED,
  TRIAL_STARTED: SERVER_EVENTS.TRIAL_STARTED,
  TRIAL_CONVERTED: SERVER_EVENTS.TRIAL_CONVERTED,
  RENEWAL: SERVER_EVENTS.SUBSCRIPTION_RENEWED,
  CANCELLATION: SERVER_EVENTS.SUBSCRIPTION_CANCELLED,
  EXPIRATION: SERVER_EVENTS.SUBSCRIPTION_EXPIRED,
}

/**
 * Mirror a subscription lifecycle event into PostHog, keyed on `app_user_id`,
 * which is the Firebase uid on both the App Store and the web rail. That shared
 * key is what joins subscription events to the iOS product event stream for the
 * same person.
 *
 * Swallows every failure. A PostHog problem must NEVER fail this webhook: a
 * non-2xx makes RevenueCat retry, and a retried entitlement event is a
 * production incident born from an analytics call.
 */
export async function forwardToPostHog(event: Record<string, any>): Promise<void> {
  try {
    const name = POSTHOG_EVENT_FOR_RC_TYPE[event?.type]
    const uid = event?.app_user_id
    if (!name || typeof uid !== 'string' || !uid) return
    const props: Record<string, string | number | boolean | null> = {
      store: sourceFromStore(event?.store),
      product_id: typeof event?.product_id === 'string' ? event.product_id : null,
      period_type: typeof event?.period_type === 'string' ? event.period_type : null,
      price: typeof event?.price === 'number' ? event.price : null,
      currency: typeof event?.currency === 'string' ? event.currency : null,
    }
    await capturePostHog(name, uid, props)
  } catch (e) {
    console.warn('[revenuecat/webhook] posthog forward failed', String(e))
  }
}

/**
 * For a `pro` subscription lifecycle event, return the entitlement's current
 * expiry (ms since epoch) and its source store. Returns null for anything that
 * is not a pro subscription with an expiry. Read-time compares proExpiresAtMs
 * to now to decide isPro, so EXPIRATION (past expiry) is surfaced, not special-cased.
 */
export function proExpiryFromEvent(
  event: Record<string, any>,
): { proExpiresAtMs: number; source: string } | null {
  if (!SUBSCRIPTION_EVENT_TYPES.has(event?.type)) return null
  const ids: unknown = event?.entitlement_ids
  if (!Array.isArray(ids) || !ids.includes(PRO_ENTITLEMENT_ID)) return null
  const expiry = event?.expiration_at_ms
  if (typeof expiry !== 'number') return null
  return { proExpiresAtMs: expiry, source: sourceFromStore(event?.store) }
}

/**
 * The allowance change a subscription event calls for, or null. RevenueCat
 * reports a refund as a CANCELLATION whose `cancel_reason` is CUSTOMER_SUPPORT.
 */
export function grantReasonFromEvent(
  event: Record<string, any>,
): Exclude<GrantReason, 'monthly_rollover'> | null {
  switch (event?.type) {
    case 'INITIAL_PURCHASE': return 'purchase'
    case 'RENEWAL': return 'renewal'
    case 'PRODUCT_CHANGE': return 'product_change'
    case 'CANCELLATION': return event?.cancel_reason === 'CUSTOMER_SUPPORT' ? 'refund' : null
    default: return null
  }
}

/**
 * RevenueCat webhook. Auth = shared secret passed as the `?secret=` URL query
 * param (configured in the RevenueCat dashboard webhook URL, sent verbatim),
 * falling back to the `Authorization` header
 * for backward compatibility. Consumable credit purchases arrive as
 * NON_RENEWING_PURCHASE; we credit `users/{uid}.voiceCredits` exactly once,
 * deduping on the RevenueCat event id inside a Firestore transaction.
 *
 * `database` is injected for testability; the route binds the live `db`.
 */
export async function revenueCatWebhookHandler(
  req: Request,
  res: Response,
  database: FirebaseFirestore.Firestore = db,
): Promise<void> {
  const provided = (req.query?.['secret'] ?? req.headers.authorization) as string | undefined
  if (provided !== config.REVENUECAT_WEBHOOK_SECRET) {
    res.status(401).json({ error: 'Invalid signature' })
    return
  }

  const event = (req.body?.event ?? {}) as Record<string, any>
  const uidAny = event.app_user_id as string | undefined
  const eventIdAny = event.id as string | undefined

  if (event.environment && event.environment !== (process.env.ARGO_AI_STORE_ENV ?? 'PRODUCTION')) {
    res.json({ok:true}); return
  }
  if (packs.has(event.product_id) || plans.has(event.product_id)) {
    if (mode() === 'off' || mode() === 'usage') { res.status(503).json({error:'Billing inactive'}); return }
    if (event.environment !== (process.env.ARGO_AI_STORE_ENV ?? 'PRODUCTION')) { res.json({ok:true}); return }
    try {
      if (await grant(event)) { res.json({ok:true}); return }
    } catch { res.status(503).json({error:'Grant pending'}); return }
  }

  // Analytics mirror, before the branching so trials (which carry no entitlement
  // expiry and therefore never reach the pro branch) are still measured.
  // Awaited rather than floated: `capturePostHog` has its own 2s timeout and
  // never rejects, and a floated promise here would log after the response and
  // make the tests non-deterministic.
  await forwardToPostHog(event)

  // --- Subscription entitlement branch (iOS IAP + web, unified by RevenueCat) ---
  const proUpdate = proExpiryFromEvent(event)
  if (proUpdate && uidAny && eventIdAny) {
    const userRef = database.collection('users').doc(uidAny)
    const eventRef = database.collection('revenuecatEvents').doc(eventIdAny)
    // Pro Plus products unlock both entitlements, so the ids decide the tier.
    const tier = tierFromEntitlementIds(event.entitlement_ids)
    await database.runTransaction(async (tx) => {
      // Firestore requires ALL reads before ANY writes in a transaction.
      const [seen, userSnap] = await Promise.all([tx.get(eventRef), tx.get(userRef)])
      if (seen.exists) return
      // RevenueCat delivers at-least-once with NO ordering guarantee: a delayed/
      // retried older event (smaller proExpiresAtMs, distinct event id so dedup
      // misses it) must not clobber a newer expiry already on the user doc.
      const storedExpiry = userSnap.exists ? (userSnap.data() as any)?.entitlement?.proExpiresAtMs : undefined
      const prior = userSnap.exists ? userSnap.data()?.entitlement : undefined
      const sameProduct = event.product_id && event.product_id === prior?.productId
      const ending = event.type === 'EXPIRATION' || (event.type === 'CANCELLATION' && event.cancel_reason === 'CUSTOMER_SUPPORT')
      // A new paid month can end before an older annual receipt. A delayed
      // cancellation for the replaced product must not cancel that month.
      const dated = Number.isSafeInteger(event.purchased_at_ms) && Number.isSafeInteger(event.event_timestamp_ms)
      const purchase = event.type === 'INITIAL_PURCHASE' || event.type === 'RENEWAL'
      const isNewer = dated && event.product_id
        ? (!prior?.eventMs || event.event_timestamp_ms > prior.eventMs) &&
          (!prior?.purchasedAtMs || event.purchased_at_ms >= prior.purchasedAtMs) &&
          (purchase || !prior?.productId || sameProduct)
        : typeof storedExpiry !== 'number' || proUpdate.proExpiresAtMs >= storedExpiry
      if (isNewer) {
        tx.set(userRef, {
          entitlement: {
            proExpiresAtMs: ending && dated ? Math.min(proUpdate.proExpiresAtMs, event.event_timestamp_ms ?? Date.now()) : proUpdate.proExpiresAtMs,
            ...(event.product_id ? {productId:event.product_id, purchasedAtMs:event.purchased_at_ms ?? null, eventMs:event.event_timestamp_ms ?? null} : {}),
            source: proUpdate.source,
            tier,
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
        }, { merge: true })
      }
      tx.set(eventRef, {
        uid: uidAny, type: event.type, entitlement: PRO_ENTITLEMENT_ID,
        proExpiresAtMs: proUpdate.proExpiresAtMs,
        applied: isNewer,
        processedAt: admin.firestore.FieldValue.serverTimestamp(),
      })
    })
    console.log('[revenuecat/webhook] entitlement', JSON.stringify({ uid: uidAny, type: event.type, proExpiresAtMs: proUpdate.proExpiresAtMs, eventId: eventIdAny }))

    // Monthly allowance. applyGrant is idempotent on its grant document, so a
    // replayed event changes nothing. A failure here is logged and not returned:
    // the entitlement above is already stored, and the account is brought up to
    // date on the user's next request (ensureCurrentPeriod) without this event.
    const reason = grantReasonFromEvent(event)
    if (database !== db && reason && isPaidTier(tier)) {
      try {
        const nowMs = Date.now()
        const at = typeof event.purchased_at_ms === 'number' ? event.purchased_at_ms
          : typeof event.event_timestamp_ms === 'number' ? event.event_timestamp_ms : nowMs
        const grant = await applyGrant({ uid: uidAny, tier, reason, eventId: eventIdAny, atMs: at, nowMs }, database)
        console.log('[revenuecat/webhook] allowance', JSON.stringify({ uid: uidAny, reason, tier, applied: grant.applied, eventId: eventIdAny }))
      } catch (e) {
        console.error('[revenuecat/webhook] allowance grant failed', JSON.stringify({ uid: uidAny, reason, eventId: eventIdAny }), e)
      }
    }
    res.json({ ok: true })
    return
  }
  if (proUpdate && (!uidAny || !eventIdAny)) {
    console.warn('[revenuecat/webhook] pro event missing uid/id', JSON.stringify({ type: event.type, uid: uidAny, eventId: eventIdAny }))
  }

  if (event.type !== 'NON_RENEWING_PURCHASE') { res.json({ ok: true }); return }

  const credits = creditsForProduct(event.product_id)
  if (credits === null || !uidAny || !eventIdAny) { res.json({ ok: true }); return }

  const userRef = database.collection('users').doc(uidAny)
  const eventRef = database.collection('revenuecatEvents').doc(eventIdAny)

  await database.runTransaction(async (tx) => {
    const seen = await tx.get(eventRef)
    if (seen.exists) return // already processed — credit nothing
    tx.set(
      userRef,
      { voiceCredits: admin.firestore.FieldValue.increment(credits) },
      { merge: true },
    )
    tx.set(eventRef, {
      uid: uidAny,
      productId: event.product_id,
      credits,
      processedAt: admin.firestore.FieldValue.serverTimestamp(),
    })
  })

  console.log('[revenuecat/webhook]', JSON.stringify({ uid: uidAny, productId: event.product_id, credits, eventId: eventIdAny }))
  res.json({ ok: true })
}

revenueCatRouter.post('/webhook', (req: Request, res: Response) => revenueCatWebhookHandler(req, res))

/**
 * Pure derivation of the caller's `pro` entitlement from their Firestore user
 * doc. `isPro` is computed at read time (`proExpiresAtMs > nowMs`), never
 * stored — an expired subscription reads false even without a fresh webhook.
 */
export function computeEntitlement(
  doc: { entitlement?: { proExpiresAtMs?: number; source?: string } } | undefined,
  nowMs: number,
): { isPro: boolean; source: string | null; expiresAt: string | null } {
  const ent = doc?.entitlement
  const exp = ent?.proExpiresAtMs
  if (typeof exp !== 'number' || !Number.isFinite(exp)) return { isPro: false, source: null, expiresAt: null }
  return {
    isPro: exp > nowMs,
    source: ent?.source ?? null,
    expiresAt: new Date(exp).toISOString(),
  }
}

/** Authed: returns the caller's computed entitlement. `firebaseAuth` sets `(req as any).uid`. */
export async function entitlementHandler(
  req: Request,
  res: Response,
  database: FirebaseFirestore.Firestore = db,
): Promise<void> {
  const uid = (req as any).uid as string
  if (!uid) { res.status(401).json({ error: 'unauthenticated' }); return }
  const snap = await database.collection('users').doc(uid).get()
  res.json(computeEntitlement(snap.exists ? (snap.data() as any) : undefined, Date.now()))
}

export const entitlementRouter = Router()
entitlementRouter.get('/', firebaseAuth, (req, res) => entitlementHandler(req, res))
