import { expect, it } from 'vitest'
import type { Offering } from '@revenuecat/purchases-js'
import { monthlyPlans, plans } from './proPlus'

const offering = (...ids: string[]) =>
  ({
    availablePackages: ids.map((identifier) => ({
      webBillingProduct: { identifier },
    })),
  }) as Offering
it('B01 requires exactly both current monthly products, regardless of order', () => {
  const { pro, pro_plus: max } = plans
  expect(monthlyPlans(offering(max, pro)).map((item) => item.webBillingProduct.identifier)).toEqual([
    pro,
    max,
  ])
  for (const ids of [[pro], [max], [pro, pro], [pro, max, 'annual'], ['com.luminalog.pro.yearly', max]]) {
    expect(monthlyPlans(offering(...ids))).toEqual([])
  }
  expect(monthlyPlans()).toEqual([])
})
