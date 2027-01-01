import { randomUUID } from 'node:crypto'
import type { PoolClient } from 'pg'
import { journalPool } from '../../db/journalDb'
import type { PaidPeriod } from '../../middleware/requirePro'
import type { UsageRecord } from '../usageLog'
import { CATALOG_VERSION, MULTIPLIER, TIER_ALLOWANCE_CREDITS, resolveProviderCost, type Tier } from './catalog'

export function mode() {
  const state = process.env.ARGO_AI_BILLING
  return state === 'usage' || state === 'shadow' || state === 'live' ? state : 'off'
}
export const plans = new Map<string, 'pro' | 'pro_plus'>([
  ['com.luminalog.pro.monthly.v2', 'pro'], ['com.luminalog.max.monthly', 'pro_plus'],
])
export const packs = new Map([['com.luminalog.ai.300', 300], ['com.luminalog.ai.1000', 1000]])

async function locked<T>(uid: string, work: (c: PoolClient) => Promise<T>): Promise<T> {
  const pool = journalPool()
  if (!pool) throw new Error('Billing unavailable')
  const c = await pool.connect()
  try {
    await c.query('BEGIN')
    await c.query('INSERT INTO ai_wallet(uid) VALUES ($1) ON CONFLICT DO NOTHING', [uid])
    await c.query('SELECT uid FROM ai_wallet WHERE uid=$1 FOR UPDATE', [uid])
    const result = await work(c)
    await c.query('COMMIT')
    return result
  } catch (err) {
    await c.query('ROLLBACK')
    throw err
  } finally { c.release() }
}

// Only invoked after the RevenueCat webhook secret has been verified.
export async function grant(event: Record<string, any>) {
  const { app_user_id: uid, product_id: sku, transaction_id: transaction, type, store, environment } = event
  const pack = packs.get(sku)
  const plan = plans.get(sku)
  if (!pack && !plan) return false
  if (environment !== (process.env.ARGO_AI_STORE_ENV ?? 'PRODUCTION')) return true
  if (typeof uid !== 'string' || !uid || uid.startsWith('$RCAnonymousID:') || !transaction || !store ||
      !Number.isSafeInteger(event.event_timestamp_ms)) throw new Error('Invalid credit event')
  if (plan && type === 'EXPIRATION') {
    if (!Number.isSafeInteger(event.purchased_at_ms) || !Number.isSafeInteger(event.expiration_at_ms)) {
      throw new Error('Missing expiration dates')
    }
    await locked(uid, async c => {
      await c.query(`UPDATE ai_wallet SET ends=least(ends,$4),event_ms=$5
        WHERE uid=$1 AND tier=$2 AND starts=$3 AND event_ms<$5`,
        [uid,plan,event.purchased_at_ms,event.expiration_at_ms,event.event_timestamp_ms])
    })
    return false
  }
  const refund = type === 'CANCELLATION' && (pack || event.cancel_reason === 'CUSTOMER_SUPPORT')
  if (!refund && !(pack ? type === 'NON_RENEWING_PURCHASE' : ['INITIAL_PURCHASE','RENEWAL'].includes(type))) return !!pack
  const key = [environment,store,transaction].join(':')
  const at = event.event_timestamp_ms
  await locked(uid, async c => {
    if (pack && refund) {
      const purchase = (await c.query('SELECT uid,sku FROM ai_grant WHERE store_key=$1',[key])).rows[0]
      if (!purchase || purchase.uid!==uid || purchase.sku!==sku) throw new Error('Unmatched refund')
    }
    const reconciled = plan && !refund && (await c.query(
      'SELECT 1 FROM ai_grant WHERE store_key=$1 AND sku=$2',['period:'+uid+':'+event.purchased_at_ms,sku])).rowCount
    const amount = reconciled ? 0 : pack ?? TIER_ALLOWANCE_CREDITS[plan!]
    const id = refund ? key + ':reversal' : key
    const insert = await c.query('INSERT INTO ai_grant VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT DO NOTHING RETURNING store_key',
      [id,uid,sku,type,refund ? -amount : amount,at])
    if (!insert.rowCount || reconciled) return
    if (pack) {
      // Negative net pack adjustments offset future packs, never subscription capacity.
      await c.query('UPDATE ai_wallet SET purchased=purchased+$2 WHERE uid=$1',[uid,refund ? -pack : pack])
      return
    }
    const start = event.purchased_at_ms
    const end = event.expiration_at_ms
    if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end)) throw new Error('Missing grant dates')
    if (refund) {
      await c.query('UPDATE ai_wallet SET ends=least(ends,$2),event_ms=$2 WHERE uid=$1 AND starts=$3 AND event_ms<$2 AND tier=$4',[uid,at,start,plan])
      return
    }
    if (end <= start) throw new Error('Invalid grant dates')
    if (end <= Date.now()) return // A delayed receipt cannot replace the current Free month.
    // Upgrades inside a paid period retain spend. Deferred product changes wait for renewal.
    await c.query(`UPDATE ai_wallet SET tier=$2,starts=$3,ends=$4,allowance=$5,event_ms=$6,
      spent=CASE WHEN tier<>'free' AND ends>$3 THEN spent ELSE 0 END,
      automatic=CASE WHEN tier<>'free' AND ends>$3 THEN automatic ELSE 0 END
      WHERE uid=$1 AND event_ms<$6 AND (tier='free' OR starts<=$3)`,[uid,plan,start,end,amount,at])
  })
  return !!pack
}

// Retiring products are honored only until the store's paid-through timestamp.
const retiring = new Set(['com.luminalog.pro.monthly', 'com.luminalog.pro.yearly'])

export async function wallet(uid: string, receipt?: PaidPeriod, request?: { feature:string; background:boolean; operation?:string|null }) {
  return locked(uid, async c => {
    const now = Date.now()
    const row = (await c.query('SELECT * FROM ai_wallet WHERE uid=$1',[uid])).rows[0]
    const sku = receipt?.productId ?? ''
    const startMs = receipt?.purchasedAtMs
    const endMs = receipt?.proExpiresAtMs ?? 0
    const paid = endMs > now && endMs < Date.UTC(2099,0,1) &&
      (startMs == null || startMs <= now)
    const metered = plans.get(sku)
    const unexpiredWallet = row.tier !== 'free' && Number(row.ends)>now
    const finishing = paid && (retiring.has(sku) || receipt?.preCatalog === true) &&
      (!unexpiredWallet || (startMs ?? 0)>Number(row.starts))
    if (finishing && !row.legacy) {
      await c.query('UPDATE ai_wallet SET legacy=true WHERE uid=$1',[uid])
    }
    // Self-heal a verified purchase that arrived before its webhook. The
    // same period must not be granted again when the webhook is replayed.
    if (metered && paid && startMs != null && Number.isSafeInteger(startMs) &&
        (row.tier==='free' || startMs>Number(row.starts)) && startMs>Number(row.event_ms)) {
      const amount = TIER_ALLOWANCE_CREDITS[metered]
      const overlap = row.tier !== 'free' && Number(row.ends)>startMs
      const spent = overlap ? row.spent : 0
      const automatic = overlap ? row.automatic : 0
      await c.query('UPDATE ai_wallet SET tier=$2,starts=$3,ends=$4,allowance=$5,spent=$6,automatic=$7,event_ms=$3 WHERE uid=$1',
        [uid,metered,startMs,endMs,amount,spent,automatic])
      await c.query("INSERT INTO ai_grant VALUES ($1,$2,$3,'verified_period',$4,$5) ON CONFLICT DO NOTHING",
        ['period:'+uid+':'+startMs,uid,sku,amount,startMs])
      Object.assign(row,{tier:metered,starts:startMs,ends:endMs,allowance:amount,spent,automatic})
    }
    // Expired subscriptions always return to the recurring Free allowance.
    // A pack is independent of the subscription period and survives this reset.
    if (!finishing && Number(row.ends)<=now) {
      const first = !receipt && !row.legacy && Number(row.starts)===0 && Number(row.event_ms)===0
      const allowance=first ? 30 : 10
      const start=new Date(now)
      const end=new Date(now)
      end.setUTCDate(1)
      end.setUTCMonth(end.getUTCMonth()+1)
      end.setUTCDate(Math.min(start.getUTCDate(),new Date(Date.UTC(end.getUTCFullYear(),end.getUTCMonth()+1,0)).getUTCDate()))
      await c.query("UPDATE ai_wallet SET tier='free',legacy=false,starts=$2,ends=$3,allowance=$4,spent=0,automatic=0 WHERE uid=$1",[uid,now,end.getTime(),allowance])
      await c.query("INSERT INTO ai_grant VALUES ($1,$2,'free','monthly',$3,$4)",['free:'+uid+':'+now,uid,allowance,now])
      Object.assign(row,{tier:'free',starts:now,ends:end.getTime(),allowance,spent:0,automatic:0})
    }
    const active = Number(row.starts) <= now && Number(row.ends) > now
    const legacy = finishing
    const tier: Tier = active ? row.tier : 'free'
    const allowance = active ? Number(row.allowance) : 0
    const spent = active ? Number(row.spent) : 0
    const automatic = active ? Number(row.automatic) : 0
    const period = Number(row.starts)
    const pending = (await c.query(`SELECT sum(included) FILTER (WHERE period=$2) AS monthly,sum(extra) AS packs
      FROM ai_hold WHERE uid=$1 AND expires>now()`, [uid,period])).rows[0]
    const monthly = Math.max(0,allowance-spent-Number(pending.monthly))
    const extra = Math.max(0,Number(row.purchased)-Number(pending.packs))
    const reserve = allowance * 0.15
    const available = request?.background ? (tier==='free' ? 0 : Math.max(0, monthly-reserve)) : monthly+extra
    let hold: string | undefined
    if (request && !legacy && available > 0) {
      hold = randomUUID()
      const max = Math.min(available, ['life_story','transcription','entry_map'].includes(request.feature) ? 100 : 20)
      const included = Math.min(monthly,max)
      await c.query(`INSERT INTO ai_hold VALUES ($1,$2,$3,$4,$5,$6,now()+interval '15 minutes')`,
        [hold,uid,request.operation ? request.feature+':'+request.operation : null,period,included,Math.max(0,max-included)])
    }
    return { tier, legacy, hold, allowanceCredits:allowance, usedCredits:spent,
      remainingCredits:monthly+extra, purchasedCredits:extra, userUsedCredits:spent-automatic,
      backgroundUsedCredits:automatic, backgroundReserveCredits:reserve,
      periodStartMs:period || null, resetsAtMs:active ? Number(row.ends) : null }
  })
}

export async function release(uid:string, id:string) {
  await locked(uid, async c => {
    await c.query(`UPDATE ai_hold SET expires=now(),included=0,extra=0 WHERE id=$1 AND uid=$2`,[id,uid])
    await c.query('DELETE FROM ai_hold WHERE id=$1 AND uid=$2 AND NOT EXISTS (SELECT 1 FROM ai_usage WHERE uid=$2 AND measurements->>\'hold\'=$1::text AND included+extra>0)',[id,uid])
  })
}

export async function settle(record:UsageRecord) {
  const { uid,feature,origin,hold,payer } = record.context
  const cost = resolveProviderCost(record)
  const requested = record.failed || payer === 'user_key' ? 0 : (cost.providerCostUsd ?? 0)*MULTIPLIER*100
  const { context, ...measures } = record
  await locked(uid,async c => {
    let included=0, extra=0
    if (hold && requested>0) {
      const row = (await c.query(`SELECT h.*,w.starts,w.ends,w.purchased,w.allowance,w.spent,
        (SELECT coalesce(sum(other.included),0) FROM ai_hold other
           WHERE other.uid=h.uid AND other.id<>h.id AND other.period=w.starts AND other.expires>now()) AS held,
        (SELECT coalesce(sum(other.extra),0) FROM ai_hold other
           WHERE other.uid=h.uid AND other.id<>h.id AND other.expires>now()) AS held_extra
        FROM ai_hold h JOIN ai_wallet w USING(uid)
        WHERE h.id=$1 AND uid=$2 AND h.expires>now()`,[hold,uid])).rows[0]
      if (row) {
        // Expand an estimate only into capacity that no other device reserved.
        const limit = Number(row.ends)>record.atMs ? Number(row.allowance) * (origin==='background' ? 0.85 : 1) : 0
        const available = Math.max(0,limit-Number(row.spent)-Number(row.held))
        included = row.period===row.starts ? Math.min(requested,available) : 0
        if (origin!=='background') extra = Math.max(0,Math.min(requested-included,Number(row.purchased)-Number(row.held_extra)))
        await c.query('UPDATE ai_hold SET included=greatest(0,included-$2),extra=greatest(0,extra-$3) WHERE id=$1',[hold,included,extra])
        await c.query('UPDATE ai_wallet SET spent=spent+$2,automatic=automatic+$3,purchased=purchased-$4 WHERE uid=$1',
          [uid,included,origin==='background'?included:0,extra])
      }
    }
    if (hold && requested > included+extra+1e-10) console.warn('[billing] provider cost above hold',feature)
    if (cost.costSource==='unknown' && !record.failed) console.warn('[billing] unpriced operation',feature)
    await c.query('INSERT INTO ai_usage VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)',
      [randomUUID(),uid,record.atMs,feature??'other',origin??'user',record.model,CATALOG_VERSION,
       { ...measures,...cost,hold,payer,requested,operation:context.operationId },included,extra])
  })
}

// Usage-only deployments report metered work without spending wallet funds.
// Rows charged under enforcement retain their actual debit, including caps.
const measured = "CASE WHEN measurements->>'hold' IS NULL THEN coalesce((measurements->>'requested')::numeric(22,12),0) ELSE (included+extra)::float8 END"

export async function periodUsage(uid: string, now = new Date()) {
  const pool = journalPool()
  if (!pool) throw new Error('Billing unavailable')
  const startMs = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 1)
  const endMs = Date.UTC(now.getUTCFullYear(), now.getUTCMonth() + 1, 1)
  const { rows } = await pool.query(
    `SELECT coalesce(sum(${measured}) FILTER (WHERE origin='user'),0) AS manual,
            coalesce(sum(${measured}) FILTER (WHERE origin='background'),0) AS automatic
       FROM ai_usage WHERE uid=$1 AND at_ms >= $2 AND at_ms < $3`, [uid, startMs, endMs])
  return { startMs, endMs, manual: rows[0].manual, automatic: rows[0].automatic }
}

export async function history(uid:string,limit:number,before:number|undefined, usageOnly = false) {
  const pool=journalPool()
  if (!pool) throw new Error('Billing unavailable')
  return (await pool.query(`SELECT id,at_ms::float8 AS "atMs",feature,origin,model,${usageOnly ? measured : "(included+extra)::float8"} AS credits
    FROM ai_usage WHERE uid=$1 AND at_ms<$2 ORDER BY at_ms DESC,id LIMIT $3`,[uid,before??Number.MAX_SAFE_INTEGER,limit])).rows
}

/** The monthly wallet counter excludes debits from permanent packs. */
export async function purchasedUsage(uid: string, start: number | null, end: number | null): Promise<number> {
  if (start == null || end == null) return 0
  const pool = journalPool()
  if (!pool) throw new Error('Billing unavailable')
  const result = await pool.query(
    'SELECT coalesce(sum(extra), 0)::float8 AS spent FROM ai_usage WHERE uid=$1 AND at_ms >= $2 AND at_ms < $3',
    [uid, start, end],
  )
  return result.rows[0].spent
}

// A terminal zero-sized hold is the replay fence even on an ambiguous timeout.
// It contains no prompt, conversation identifier or media.
export async function reserveImage(uid: string, operation: string, credits: number) {
  return reserveMedia(uid,'companion_image',operation,credits)
}

export function reserveVideo(uid:string, operation:string, credits:number) {
  return reserveMedia(uid,'companion_video',operation,credits)
}

async function reserveMedia(uid:string, feature:'companion_image'|'companion_video', operation:string, credits:number) {
  if (!Number.isFinite(credits) || credits<=0) throw new Error('Invalid reservation')
  return locked(uid, async c => {
    const key = feature + ':' + operation
    const state = await imageState(c,uid,key)
    if (state) return { state }
    const w = (await c.query(`SELECT w.*,
      (SELECT coalesce(sum(included),0) FROM ai_hold WHERE uid=w.uid AND period=w.starts AND expires>clock_timestamp()) AS held,
      (SELECT coalesce(sum(extra),0) FROM ai_hold WHERE uid=w.uid AND expires>clock_timestamp()) AS packs
      FROM ai_wallet w WHERE uid=$1`, [uid])).rows[0]
    const monthly = Number(w.ends)>Date.now() ? Math.max(0,w.allowance-w.spent-w.held) : 0
    const included = Math.min(credits,monthly)
    const extra = credits-included
    if (w.legacy || extra > Math.max(0,w.purchased-w.packs)) return { state:'insufficient' }
    const id = randomUUID()
    await c.query("INSERT INTO ai_hold VALUES ($1,$2,$3,$4,$5,$6,clock_timestamp()+interval '2 minutes')",
      [id,uid,key,w.starts,included,extra])
    return { state:'reserved', id }
  })
}

export async function finishImage(uid:string, id:string, success?: { model:string; inputs:number; usd:number }) {
  return finishMedia(uid,id,'companion_image',success && {model:success.model,meta:{
    provider:'venice',imageCount:1,inputImageCount:success.inputs,providerCostUsd:success.usd,costSource:'catalog'
  }})
}

export function finishVideo(uid:string,id:string, seconds?:number) {
  return finishMedia(uid,id,'companion_video',seconds ? {model:'openspline-low',meta:{
    provider:'openspline',videoSeconds:seconds,costSource:'unknown'
  }} : undefined)
}

async function finishMedia(uid:string,id:string,feature:'companion_image'|'companion_video',success?:{model:string;meta:object}) {
  return locked(uid, async c => {
    const h = (await c.query(`SELECT * FROM ai_hold WHERE uid=$1 AND id=$2
      AND split_part(operation,':',1)=$3 AND included+extra>0 AND expires>clock_timestamp()`,[uid,id,feature])).rows[0]
    if (!h) return !!(await c.query('SELECT 1 FROM ai_usage WHERE uid=$1 AND id=$2 AND feature=$3',[uid,id,feature])).rowCount
    if (success) {
      const updated = await c.query(`UPDATE ai_wallet SET spent=spent+$3,purchased=purchased-$4
        WHERE uid=$1 AND (starts=$2 OR $3::numeric=0) AND (purchased >= $4 OR $4::numeric=0) AND spent+$3<=allowance`,
        [uid,h.period,h.included,h.extra])
      if (!updated.rowCount) throw new Error('Reservation changed')
      await c.query("INSERT INTO ai_usage VALUES ($1,$2,$3,$4,'user',$5,$6,$7,$8,$9)",
        [id,uid,Date.now(),feature,success.model,CATALOG_VERSION,{...success.meta,hold:id,operation:h.operation.slice(feature.length+1),
          requested:Number(h.included)+Number(h.extra)},h.included,h.extra])
    }
    await c.query('UPDATE ai_hold SET expires=to_timestamp(0),included=0,extra=0 WHERE id=$1',[id])
    return !!success
  })
}

async function imageState(c:PoolClient, uid:string, key:string) {
  const prior = (await c.query(`SELECT h.expires>clock_timestamp() AS active, u.id AS paid
    FROM ai_hold h LEFT JOIN ai_usage u ON u.uid=h.uid AND u.id=h.id
    WHERE h.uid=$1 AND h.operation=$2`, [uid,key])).rows[0]
  if (!prior) return undefined
  return prior.paid ? 'paid' : prior.active ? 'pending' : 'failed'
}

export async function imageStatus(uid:string, operation:string) {
  return locked(uid, async c => (await imageState(c,uid,'companion_image:'+operation)) ?? 'unknown')
}
