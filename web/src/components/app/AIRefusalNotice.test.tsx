// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

vi.mock('@/components/app/SubscribeButton', () => ({
  default: ({ label, tier }: { label: string; tier?: string }) => <button type="button">{label}:{tier ?? 'pro'}</button>,
}))
vi.mock('@/components/app/ProPlusUpgrade', () => ({ default: () => <span>pro-plus-upgrade</span> }))

import AIRefusalNotice from './AIRefusalNotice'

afterEach(cleanup)

const body = {
  error: 'allowance_exhausted' as const,
  tier: 'pro' as const,
  remainingCredits: 0,
  resetsAtMs: Date.UTC(2027, 0, 15, 12),
  upgradeTier: 'pro_plus' as const,
}

describe('AIRefusalNotice', () => {
  it('shows the allowance-used state with the reset date, the upgrade and the own-key pointer', () => {
    render(<AIRefusalNotice refusal={{ kind: 'allowance_used', body }} feature="Chat" />)
    expect(screen.getByText(/You have used this month.s AI allowance/)).toBeTruthy()
    expect(screen.getByText(/Your allowance resets on January 15, 2027\./)).toBeTruthy()
    expect(screen.getByText('pro-plus-upgrade')).toBeTruthy()
    const link = screen.getByRole('link', { name: 'Use your own AI key in Settings' })
    expect(link.getAttribute('href')).toBe('/settings')
    expect(screen.queryByText(/is part of Argo Pro/)).toBeNull()
  })

  it('offers no upgrade when the server names none (already on the top tier)', () => {
    render(<AIRefusalNotice refusal={{ kind: 'allowance_used', body: { ...body, tier: 'pro_plus', upgradeTier: null } }} />)
    expect(screen.queryByText('pro-plus-upgrade')).toBeNull()
    expect(screen.getByRole('link', { name: 'Use your own AI key in Settings' })).toBeTruthy()
  })

  it('still explains the reset when the server sent no date', () => {
    render(<AIRefusalNotice refusal={{ kind: 'allowance_used', body: { ...body, resetsAtMs: null } }} />)
    expect(screen.getByText(/resets at the start of your next monthly period/)).toBeTruthy()
  })

  it('shows the Pro upsell for pro_required, with no allowance copy', () => {
    render(<AIRefusalNotice refusal={{ kind: 'pro_required' }} feature="Search" />)
    expect(screen.getByText('Search is part of Argo Pro')).toBeTruthy()
    expect(screen.getByRole('button', { name: 'Upgrade to Pro:pro' })).toBeTruthy()
    expect(screen.getByRole('link', { name: 'See plans' }).getAttribute('href')).toBe('/pricing')
    expect(screen.queryByText(/allowance/)).toBeNull()
    expect(screen.queryByText('pro-plus-upgrade')).toBeNull()
  })
})

it('gives an exhausted Free account both a top-up and a plan comparison', () => {
  render(<AIRefusalNotice refusal={{ kind: 'allowance_used', body: { ...body, tier: 'free', upgradeTier: null } }} />)
  expect(screen.getByRole('link', { name: 'Add credits in Settings' }).getAttribute('href')).toBe('/settings')
  expect(screen.getByRole('link', { name: 'Compare Pro and Max' }).getAttribute('href')).toBe('/pricing')
  expect(screen.queryByText('pro-plus-upgrade')).toBeNull()
})
