// @vitest-environment jsdom
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { cleanup, render, screen, fireEvent } from '@testing-library/react'
import { plans, packs } from '@/lib/billing/proPlus'
import SubscriptionCard from './SubscriptionCard'

const sdk = vi.hoisted(() => ({
  getCustomerInfo: vi.fn(),
  getOfferings: vi.fn(),
  purchase: vi.fn(),
  changeUser: vi.fn(),
  uid: 'alice',
}))
vi.mock('@/lib/session/session-context', () => ({ useSession: () => ({ uid: sdk.uid }) }))
vi.mock('@revenuecat/purchases-js', () => ({
  Purchases: { configure: () => sdk },
  ErrorCode: { UserCancelledError: 1, PaymentPendingError: 20 },
}))
vi.mock('@/lib/billing/revenuecat', async (importOriginal) => ({
  ...(await importOriginal<object>()),
  BILLING_ENABLED: true,
}))
const customer = (active = {}) => ({ entitlements: { active }, managementURL: 'https://example.com/manage' })
const product = (identifier: string) => ({
  webBillingProduct: { identifier, currentPrice: { formattedPrice: 'RM 12.00' } },
})
beforeEach(() => {
  vi.stubEnv('NEXT_PUBLIC_RC_WEB_BILLING_KEY', 'synthetic')
  sdk.uid = 'alice'
  sdk.getCustomerInfo.mockResolvedValue(customer())
  sdk.getOfferings.mockResolvedValue({
    all: {
      journal_v2: { availablePackages: Object.values(plans).map(product) },
      ai_packs: { availablePackages: Object.keys(packs).map(product) },
    },
  })
})
afterEach(() => {
  cleanup()
  vi.clearAllMocks()
  vi.unstubAllEnvs()
})
it('B01 shows the store price and refreshes on success without navigating', async () => {
  sdk.purchase.mockResolvedValue({ customerInfo: customer({ pro: { store: 'rc_billing' } }) })
  render(<SubscriptionCard />)
  fireEvent.click(await screen.findByText(/Pro · 600 credits · RM/))
  expect(await screen.findByText(/Subscription confirmed/)).toBeTruthy()
  expect(screen.getByRole('link').getAttribute('href')).toBe('https://example.com/manage')
  expect(screen.queryByText(/Max · 2,200/)).toBeNull()
})
it.each([
  [1, /cancelled/],
  [20, /Payment pending/],
  [99, /unconfirmed/],
] as const)('B03 handles checkout error %i', async (errorCode, message) => {
  sdk.purchase.mockRejectedValue({ errorCode })
  render(<SubscriptionCard />)
  fireEvent.click(await screen.findByText(/300 credits · RM/))
  expect(await screen.findByText(message)).toBeTruthy()
  expect(sdk.purchase).toHaveBeenCalledTimes(1)
})
it('B02 routes Apple to its store and removes the old plan on account switch', async () => {
  sdk.getCustomerInfo.mockResolvedValueOnce(
    customer({
      pro: {
        productIdentifier: 'com.luminalog.pro.yearly',
        store: 'app_store',
        expirationDate: new Date(2030, 0, 1),
      },
    }),
  )
  const view = render(<SubscriptionCard />)
  expect(await screen.findByText(/legacy plan/)).toBeTruthy()
  expect(screen.getByText(/Apple Subscriptions/)).toBeTruthy()
  sdk.uid = 'bob'
  view.rerender(<SubscriptionCard />)
  expect(screen.queryByText(/legacy plan/)).toBeNull()
  expect(await screen.findByText(/Free ·/)).toBeTruthy()
  expect(sdk.changeUser).toHaveBeenCalledWith('bob')
})

it('B01 retries a failed offering, refreshes purchases and hides a missing plan', async () => {
  sdk.getOfferings.mockRejectedValueOnce(new Error('offline')).mockResolvedValueOnce({ all: {} })
  render(<SubscriptionCard />)
  expect(await screen.findByText(/Could not check/)).toBeTruthy()
  fireEvent.click(screen.getByRole('button', { name: /Restore or refresh/ }))
  expect(await screen.findByText(/Purchases refreshed/)).toBeTruthy()
  expect(screen.queryByText(/600 credits/)).toBeNull()
  expect(sdk.getCustomerInfo).toHaveBeenCalledTimes(2)
})
it.each(Object.keys(packs))('B03 submits %s once and awaits server confirmation', async (identifier) => {
  sdk.purchase.mockResolvedValue({ customerInfo: customer() })
  render(<SubscriptionCard />)
  const label = identifier.endsWith('300') ? /300 credits · RM/ : /1,000 credits · RM/
  fireEvent.click(await screen.findByText(label))
  expect(await screen.findByText(/Confirmation pending/)).toBeTruthy()
  expect(sdk.purchase).toHaveBeenCalledWith({ rcPackage: product(identifier) })
  expect(screen.getByText(/Free ·/)).toBeTruthy()
})
