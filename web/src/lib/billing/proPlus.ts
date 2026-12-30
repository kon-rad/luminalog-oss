import type { Offering } from '@revenuecat/purchases-js'

export const plans = {
  pro: 'com.luminalog.pro.monthly.v2',
  pro_plus: 'com.luminalog.max.monthly',
}
export const packs = { 'com.luminalog.ai.300': 300, 'com.luminalog.ai.1000': 1000 }

export function monthlyPlans(offering?: Offering) {
  const items = offering?.availablePackages ?? []
  const find = (id: string) => items.find((item) => item.webBillingProduct?.identifier === id)
  const pro = find(plans.pro)
  const max = find(plans.pro_plus)
  if (items.length !== 2 || !pro || !max) return []
  return [pro, max]
}
