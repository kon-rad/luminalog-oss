// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'
import type { Entitlement } from '@/lib/billing/useEntitlement'

const state = vi.hoisted(() => ({
  billing: true,
  available: true,
  ent: { status: 'inactive', tier: null, store: 'unknown', managementURL: null } as unknown,
}))

vi.mock('@/lib/session/session-context', () => ({ useSession: () => ({ uid: 'alice' }) }))
vi.mock('@/lib/billing/revenuecat', () => ({ get BILLING_ENABLED() { return state.billing } }))
vi.mock('@/lib/billing/useEntitlement', () => ({ useEntitlement: () => state.ent }))
vi.mock('@/lib/billing/proPlus', () => ({ useProPlusAvailable: () => state.available }))
vi.mock('@/components/app/SubscribeButton', () => ({
  default: ({ label, tier }: { label: string; tier?: string }) => <button type="button">{label}:{tier ?? 'pro'}</button>,
}))

import ProPlusUpgrade from './ProPlusUpgrade'
import SubscriptionCard from './SubscriptionCard'

const ent = (over: Partial<Entitlement>): Entitlement =>
  ({ status: 'active', tier: 'pro', store: 'rc_billing', managementURL: 'https://billing.example/portal', ...over })

beforeEach(() => {
  state.billing = true
  state.available = true
  state.ent = ent({ status: 'inactive', tier: null, store: 'unknown', managementURL: null })
})
afterEach(cleanup)

describe('ProPlusUpgrade', () => {
  it('renders nothing when the offering has no Pro Plus package', () => {
    state.available = false
    for (const e of [ent({}), ent({ status: 'inactive', tier: null })]) {
      state.ent = e
      const { container } = render(<ProPlusUpgrade />)
      expect(container.innerHTML).toBe('')
      cleanup()
    }
  })

  it('renders nothing while billing is off', () => {
    state.billing = false
    state.ent = ent({})
    expect(render(<ProPlusUpgrade />).container.innerHTML).toBe('')
  })

  it('offers checkout to someone who is not subscribed', () => {
    render(<ProPlusUpgrade />)
    expect(screen.getByRole('button', { name: 'Get Pro Plus:pro_plus' })).toBeTruthy()
  })

  it('sends a web-billed Pro subscriber to the billing portal, never to a second checkout', () => {
    state.ent = ent({})
    render(<ProPlusUpgrade />)
    expect(screen.getByRole('link', { name: 'Upgrade to Pro Plus' }).getAttribute('href')).toBe('https://billing.example/portal')
    expect(screen.queryByRole('button')).toBeNull()
  })

  it('points an App Store subscriber at the iPhone app', () => {
    state.ent = ent({ store: 'app_store', managementURL: null })
    render(<ProPlusUpgrade />)
    expect(screen.getByText(/open Argo on your iPhone/)).toBeTruthy()
    expect(screen.queryByRole('button')).toBeNull()
    expect(screen.queryByRole('link')).toBeNull()
  })

  it('renders nothing for Pro Plus, for a granted plan, and while the entitlement loads', () => {
    for (const e of [
      ent({ tier: 'pro_plus' }),
      ent({ store: 'promotional', managementURL: null }),
      ent({ status: 'loading', tier: null }),
    ]) {
      state.ent = e
      const { container } = render(<ProPlusUpgrade />)
      expect(container.innerHTML).toBe('')
      cleanup()
    }
  })
})

describe('SubscriptionCard tiers', () => {
  it('labels Pro and offers the Pro Plus upgrade', () => {
    state.ent = ent({})
    render(<SubscriptionCard />)
    expect(screen.getByText('Argo Pro')).toBeTruthy()
    expect(screen.getByRole('link', { name: 'Upgrade to Pro Plus' })).toBeTruthy()
    expect(screen.getByRole('link', { name: 'Manage subscription' })).toBeTruthy()
  })

  it('labels Pro Plus and offers no upgrade', () => {
    state.ent = ent({ tier: 'pro_plus' })
    render(<SubscriptionCard />)
    expect(screen.getByText('Argo Pro Plus')).toBeTruthy()
    expect(screen.queryByRole('link', { name: 'Upgrade to Pro Plus' })).toBeNull()
  })

  it('offers both plans to a free account when Pro Plus is on offer, and only Pro when it is not', () => {
    render(<SubscriptionCard />)
    expect(screen.getByText('Free plan')).toBeTruthy()
    expect(screen.getByRole('button', { name: 'Upgrade to Pro:pro' })).toBeTruthy()
    expect(screen.getByRole('button', { name: 'Get Pro Plus:pro_plus' })).toBeTruthy()
    cleanup()

    state.available = false
    render(<SubscriptionCard />)
    expect(screen.getByRole('button', { name: 'Upgrade to Pro:pro' })).toBeTruthy()
    expect(screen.queryByRole('button', { name: /Pro Plus/ })).toBeNull()
  })

  it('is unchanged for a Pro subscriber when Pro Plus is not on offer', () => {
    state.available = false
    state.ent = ent({})
    render(<SubscriptionCard />)
    expect(screen.getByText('Argo Pro')).toBeTruthy()
    expect(screen.queryByText(/Pro Plus/)).toBeNull()
  })
})
