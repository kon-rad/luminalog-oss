'use client'
import { useEffect, useState } from 'react'
import type { Offering, Package } from '@revenuecat/purchases-js'
import { BILLING_ENABLED, getPurchases } from './revenuecat'

export type PlanId = '$rc_monthly' | '$rc_annual'
export type PlanTier = 'pro' | 'pro_plus'

const squash = (value: string | undefined | null) => (value ?? '').toLowerCase().replace(/[^a-z0-9]/g, '')

/**
 * True when a package sells Pro Plus. The offering is the only source: a
 * package counts when its own identifier or its product identifier names
 * Pro Plus (`pro_plus_monthly`, `com.example.proplus.yearly`, and so on).
 * Nothing here knows a price or assumes the product exists.
 */
export function isProPlusPackage(pkg: Package): boolean {
  return [pkg.identifier, pkg.webBillingProduct?.identifier].some(id => squash(id).includes('proplus'))
}

function isAnnual(pkg: Package): boolean {
  const id = squash(pkg.identifier) + ' ' + squash(pkg.webBillingProduct?.identifier)
  return /annual|year/.test(id)
}

/**
 * Pick the package for a tier and billing period out of an offering.
 *
 * Pro keeps its existing lookup by RevenueCat's standard package identifier.
 * Pro Plus packages are custom, so they are matched by name; when the wanted
 * period is not on offer the other Pro Plus package is returned rather than
 * nothing.
 */
export function findPackage(offering: Offering | null | undefined, tier: PlanTier, plan: PlanId): Package | undefined {
  const packages = offering?.availablePackages ?? []
  if (tier === 'pro') return packages.find(p => p.identifier === plan && !isProPlusPackage(p))
  const plus = packages.filter(isProPlusPackage)
  const wantAnnual = plan === '$rc_annual'
  return plus.find(p => isAnnual(p) === wantAnnual) ?? plus[0]
}

/**
 * Whether the current RevenueCat offering contains a Pro Plus package. False
 * while loading, when billing is off, and on any SDK failure, so a Pro Plus
 * option is never drawn for a product that cannot be bought.
 */
export function useProPlusAvailable(uid: string | null): boolean {
  const [state, setState] = useState<{ uid: string; available: boolean } | null>(null)
  useEffect(() => {
    if (!BILLING_ENABLED || !uid) return
    let cancelled = false
    ;(async () => {
      let available = false
      try {
        const purchases = await getPurchases(uid)
        const offerings = await purchases.getOfferings()
        const offering = offerings.current ?? offerings.all['default']
        available = Boolean(findPackage(offering, 'pro_plus', '$rc_monthly'))
      } catch {
        // Unknown means not offered.
      }
      if (!cancelled) setState({ uid, available })
    })()
    return () => { cancelled = true }
  }, [uid])
  return Boolean(uid && state?.uid === uid && state.available)
}
