import { mode, history, wallet, packs, purchasedUsage, periodUsage } from '../services/credits/ledger'
import { Router, Request, Response } from 'express'
import admin from 'firebase-admin'
import { db, firebaseAuth } from '../middleware/firebaseAuth'
import { resolveEntitlement, fetchRevenueCatEntitlement, type RevenueCatLookup } from '../middleware/requirePro'
import { ensureCurrentPeriod } from '../services/credits/accounts'
import {
  CATALOG_VERSION, TIER_ALLOWANCE_CREDITS, backgroundReserveMicroUsd, creditsFromMicroUsd,
} from '../services/credits/catalog'
import { USAGE_COLLECTION, usageEventIdRange } from '../services/credits/metering'

// ---------------------------------------------------------------------------
// The caller's monthly AI allowance, for display. The server is the only
// authority: clients show these numbers and never compute them.
//
//   GET /v1/credits        the current period: allowance, used, remaining
//   GET /v1/credits/usage  the caller's recent hosted AI calls, newest first
//
// Neither response ever contains a prompt, a reply or journal content.
// ---------------------------------------------------------------------------

const CATALOG = {
  pro: { allowanceCredits: TIER_ALLOWANCE_CREDITS.pro },
  pro_plus: { allowanceCredits: TIER_ALLOWANCE_CREDITS.pro_plus },
}

const USAGE_DEFAULT_LIMIT = 50
const USAGE_MAX_LIMIT = 200

export interface CreditsDeps {
  database?: FirebaseFirestore.Firestore
  lookup?: RevenueCatLookup
  now?: () => number
}

export async function creditsHandler(req: Request, res: Response, deps: CreditsDeps = {}): Promise<void> {
  const uid = (req as any).uid as string | undefined
  if (!uid) { res.status(401).json({ error: 'unauthenticated' }); return }
  const database = deps.database ?? db
  try {
    if (!deps.database && mode() !== 'live') { res.sendStatus(404); return }
    const entitlement = await resolveEntitlement(uid, database, deps.lookup ?? fetchRevenueCatEntitlement, !deps.database)
    res.setHeader('Cache-Control', 'no-store')
    if (!deps.database) {
      const balance = await wallet(uid,entitlement.period)
      if (balance.legacy) { res.sendStatus(404); return }
      const purchasedUsedCredits = await purchasedUsage(uid, balance.periodStartMs, balance.resetsAtMs)
      res.json({...balance, purchasedUsedCredits, catalog:CATALOG, catalogVersion:CATALOG_VERSION, packs:Object.fromEntries(packs)})
      return
    }
    if (!entitlement.isPro || entitlement.tier === 'free') {
      res.json({
        tier: 'free', allowanceCredits: 0, usedCredits: 0, remainingCredits: 0,
        userUsedCredits: 0, backgroundUsedCredits: 0, backgroundReserveCredits: 0,
        periodStartMs: null, resetsAtMs: null, catalogVersion: CATALOG_VERSION, catalog: CATALOG,
      })
      return
    }
    const account = await ensureCurrentPeriod(uid, entitlement.tier, (deps.now ?? Date.now)(), database)
    const background = Math.min(account.backgroundUsedMicroUsd, account.usedMicroUsd)
    res.json({
      tier: account.tier,
      allowanceCredits: creditsFromMicroUsd(account.allowanceMicroUsd),
      usedCredits: creditsFromMicroUsd(account.usedMicroUsd),
      remainingCredits: creditsFromMicroUsd(Math.max(0, account.allowanceMicroUsd - account.usedMicroUsd)),
      userUsedCredits: creditsFromMicroUsd(account.usedMicroUsd - background),
      backgroundUsedCredits: creditsFromMicroUsd(background),
      backgroundReserveCredits: creditsFromMicroUsd(backgroundReserveMicroUsd(account.allowanceMicroUsd)),
      periodStartMs: account.periodStartMs,
      resetsAtMs: account.periodEndMs,
      catalogVersion: CATALOG_VERSION,
      catalog: CATALOG,
    })
  } catch (e) {
    console.error('[credits]', e)
    res.status(500).json({ error: 'Credits unavailable' })
  }
}

/** A positive whole number from a query value, or undefined. */
function wholeNumber(value: unknown): number | undefined {
  if (typeof value !== 'string' || !/^\d{1,16}$/.test(value)) return undefined
  const n = Number(value)
  return Number.isSafeInteger(n) ? n : undefined
}

export async function creditsUsageHandler(req: Request, res: Response, deps: CreditsDeps = {}): Promise<void> {
  const uid = (req as any).uid as string | undefined
  if (!uid) { res.status(401).json({ error: 'unauthenticated' }); return }
  const database = deps.database ?? db
  const limit = Math.min(USAGE_MAX_LIMIT, Math.max(1, wholeNumber(req.query?.limit) ?? USAGE_DEFAULT_LIMIT))
  const before = wholeNumber(req.query?.before)
  try {
    if (!deps.database) {
      const usageOnly = mode() === 'usage'
      if (mode() !== 'live' && !usageOnly) { res.sendStatus(404); return }
      const items = await history(uid, limit, before, usageOnly)
      const measuredPeriod = usageOnly && before == null ? await periodUsage(uid) : undefined
      res.setHeader('Cache-Control','no-store')
      res.json({items, measuredPeriod, nextBefore:items.length===limit ? items[items.length-1].atMs : null})
      return
    }
    // Usage ids sort newest first within a user, so a page is a plain id range.
    const range = usageEventIdRange(uid, before)
    const idField = admin.firestore.FieldPath.documentId()
    const snap = await database.collection(USAGE_COLLECTION)
      .where(idField, '>=', range.from).where(idField, '<', range.to)
      .orderBy(idField).limit(limit).get()
    const items = snap.docs
      .map(doc => ({ id: doc.id, data: doc.data() as Record<string, any> }))
      // Ownership is the stored uid, never the shape of the id.
      .filter(({ data }) => data.uid === uid && typeof data.atMs === 'number')
      .map(({ id, data }) => ({
        id,
        atMs: data.atMs as number,
        feature: typeof data.feature === 'string' ? data.feature : 'other',
        origin: data.origin === 'background' ? 'background' : 'user',
        credits: creditsFromMicroUsd(typeof data.chargedMicroUsd === 'number' ? data.chargedMicroUsd : 0),
        model: typeof data.model === 'string' ? data.model : null,
        ...(typeof data.personaId === 'string' && data.personaId ? { personaId: data.personaId } : {}),
        ...(typeof data.unit === 'string' && data.unit ? { unit: data.unit } : {}),
      }))
    const last = snap.docs.length === limit ? (snap.docs[snap.docs.length - 1].data() as any)?.atMs : undefined
    res.setHeader('Cache-Control', 'no-store')
    res.json({ items, nextBefore: typeof last === 'number' ? last : null })
  } catch (e) {
    console.error('[credits/usage]', e)
    res.status(500).json({ error: 'Usage unavailable' })
  }
}

export const creditsRouter = Router()
creditsRouter.get('/', firebaseAuth, (req, res) => creditsHandler(req, res))
creditsRouter.get('/usage', firebaseAuth, (req, res) => creditsUsageHandler(req, res))
