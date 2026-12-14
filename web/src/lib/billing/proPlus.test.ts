import { describe, expect, it, vi } from 'vitest'
import type { Offering, Package } from '@revenuecat/purchases-js'

vi.mock('./revenuecat', () => ({ BILLING_ENABLED: true, getPurchases: vi.fn() }))

import { findPackage, isProPlusPackage } from './proPlus'

const pkg = (identifier: string, productId: string) =>
  ({ identifier, webBillingProduct: { identifier: productId } }) as unknown as Package
const offering = (...packages: Package[]) => ({ availablePackages: packages }) as unknown as Offering

const proMonthly = pkg('$rc_monthly', 'pro_monthly')
const proAnnual = pkg('$rc_annual', 'pro_yearly')
const plusMonthly = pkg('pro_plus_monthly', 'proplus.monthly')
const plusAnnual = pkg('pro_plus_annual', 'proplus.yearly')

describe('Pro Plus packages', () => {
  it('recognises Pro Plus by package or product identifier, and never plain Pro', () => {
    expect(isProPlusPackage(plusMonthly)).toBe(true)
    expect(isProPlusPackage(pkg('custom_a', 'com.example.proplus.yearly'))).toBe(true)
    expect(isProPlusPackage(pkg('Pro-Plus', 'x'))).toBe(true)
    expect(isProPlusPackage(proMonthly)).toBe(false)
    expect(isProPlusPackage(proAnnual)).toBe(false)
    expect(isProPlusPackage({ identifier: '$rc_monthly' } as unknown as Package)).toBe(false)
  })

  it('finds Pro packages by the standard identifier', () => {
    const all = offering(proMonthly, proAnnual, plusMonthly, plusAnnual)
    expect(findPackage(all, 'pro', '$rc_monthly')).toBe(proMonthly)
    expect(findPackage(all, 'pro', '$rc_annual')).toBe(proAnnual)
  })

  it('never sells a Pro Plus product through the Pro button', () => {
    const misfiled = pkg('$rc_monthly', 'proplus.monthly')
    expect(findPackage(offering(misfiled), 'pro', '$rc_monthly')).toBeUndefined()
  })

  it('finds Pro Plus packages by period, falling back to the other period', () => {
    const all = offering(proMonthly, proAnnual, plusMonthly, plusAnnual)
    expect(findPackage(all, 'pro_plus', '$rc_monthly')).toBe(plusMonthly)
    expect(findPackage(all, 'pro_plus', '$rc_annual')).toBe(plusAnnual)
    expect(findPackage(offering(proMonthly, plusAnnual), 'pro_plus', '$rc_monthly')).toBe(plusAnnual)
  })

  it('finds nothing when the offering has no Pro Plus package or does not exist', () => {
    expect(findPackage(offering(proMonthly, proAnnual), 'pro_plus', '$rc_monthly')).toBeUndefined()
    expect(findPackage(null, 'pro_plus', '$rc_monthly')).toBeUndefined()
    expect(findPackage(undefined, 'pro', '$rc_monthly')).toBeUndefined()
  })
})
