'use client'
import { useEffect, useState } from 'react'
import { getPurchases, PRO_ENTITLEMENT_ID, PRO_PLUS_ENTITLEMENT_ID } from './revenuecat'
import type { EntitlementStore } from './manage'

export type EntitlementTier = 'pro' | 'pro_plus'

export type Entitlement = {
  /** `active` for every paid tier, so a gate that only asks "is this Pro?" keeps working. */
  status: 'loading' | 'active' | 'inactive'
  /** Which paid tier is active, or null while loading and when there is none. */
  tier: EntitlementTier | null
  /** Which rail billed the subscription. Decides where "Manage" sends them. */
  store: EntitlementStore
  /** RevenueCat's management link, or null when there is nothing to manage. */
  managementURL: string | null
}

const LOADING: Entitlement = { status: 'loading', tier: null, store: 'unknown', managementURL: null }

/** Reads the `pro` and `pro_plus` entitlements from the RevenueCat Web SDK for the signed-in uid. */
export function useEntitlement(uid: string | null): Entitlement {
  const [ent, setEnt] = useState<Entitlement>(LOADING)
  useEffect(() => {
    if (!uid) {
      setEnt(LOADING)
      return
    }
    let cancelled = false
    ;(async () => {
      try {
        const purchases = await getPurchases(uid)
        const info = await purchases.getCustomerInfo()
        const pro = info?.entitlements?.active?.[PRO_ENTITLEMENT_ID]
        // A Pro Plus product unlocks both entitlements. Reading `pro_plus` on
        // its own as well means a misconfigured product still counts as paid.
        const plus = info?.entitlements?.active?.[PRO_PLUS_ENTITLEMENT_ID]
        const paid = plus ?? pro
        if (cancelled) return
        setEnt({
          status: paid ? 'active' : 'inactive',
          tier: plus ? 'pro_plus' : pro ? 'pro' : null,
          store: (paid?.store as EntitlementStore) ?? 'unknown',
          managementURL: info?.managementURL ?? null,
        })
      } catch {
        // Fail closed for gating; the UI may retry.
        if (!cancelled) setEnt({ status: 'inactive', tier: null, store: 'unknown', managementURL: null })
      }
    })()
    return () => { cancelled = true }
  }, [uid])
  return ent
}
