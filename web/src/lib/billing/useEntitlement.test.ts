// @vitest-environment jsdom
import { renderHook, waitFor } from '@testing-library/react'
import { vi, describe, it, expect, beforeEach } from 'vitest'

const getCustomerInfo = vi.fn()
vi.mock('./revenuecat', () => ({
  PRO_ENTITLEMENT_ID: 'pro',
  PRO_PLUS_ENTITLEMENT_ID: 'pro_plus',
  BILLING_ENABLED: true,
  getPurchases: vi.fn(async () => ({ getCustomerInfo })),
}))

import { useEntitlement } from './useEntitlement'

describe('useEntitlement', () => {
  // Block body on purpose: a function returned from beforeEach is run as a
  // teardown, and returning the mock would call it again after every test.
  beforeEach(() => { getCustomerInfo.mockReset() })

  it('is loading with a null uid and never calls the SDK', () => {
    const { result } = renderHook(() => useEntitlement(null))
    expect(result.current.status).toBe('loading')
    expect(getCustomerInfo).not.toHaveBeenCalled()
  })

  it('reports active when the pro entitlement is present', async () => {
    getCustomerInfo.mockResolvedValue({ entitlements: { active: { pro: { identifier: 'pro' } } } })
    const { result } = renderHook(() => useEntitlement('uid_1'))
    await waitFor(() => expect(result.current.status).toBe('active'))
  })

  it('reports inactive when pro is absent', async () => {
    getCustomerInfo.mockResolvedValue({ entitlements: { active: {} } })
    const { result } = renderHook(() => useEntitlement('uid_1'))
    await waitFor(() => expect(result.current.status).toBe('inactive'))
  })

  it('reports the pro tier for a Pro subscriber', async () => {
    getCustomerInfo.mockResolvedValue({ entitlements: { active: { pro: { identifier: 'pro', store: 'rc_billing' } } } })
    const { result } = renderHook(() => useEntitlement('uid_1'))
    await waitFor(() => expect(result.current.status).toBe('active'))
    expect(result.current.tier).toBe('pro')
    expect(result.current.store).toBe('rc_billing')
  })

  it('stays active and reports pro_plus when both entitlements are present', async () => {
    getCustomerInfo.mockResolvedValue({
      entitlements: { active: { pro: { identifier: 'pro', store: 'app_store' }, pro_plus: { identifier: 'pro_plus', store: 'app_store' } } },
    })
    const { result } = renderHook(() => useEntitlement('uid_1'))
    await waitFor(() => expect(result.current.tier).toBe('pro_plus'))
    expect(result.current.status).toBe('active')
    expect(result.current.store).toBe('app_store')
  })

  it('has no tier while loading and when inactive', async () => {
    expect(renderHook(() => useEntitlement(null)).result.current.tier).toBeNull()

    getCustomerInfo.mockResolvedValue({ entitlements: { active: {} } })
    const { result } = renderHook(() => useEntitlement('uid_1'))
    await waitFor(() => expect(result.current.status).toBe('inactive'))
    expect(result.current.tier).toBeNull()
  })

  it('fails closed with no tier when the SDK throws', async () => {
    getCustomerInfo.mockImplementation(async () => { throw new Error('sdk down') })
    const { result } = renderHook(() => useEntitlement('uid_2'))
    await waitFor(() => expect(result.current.status).toBe('inactive'))
    expect(result.current.tier).toBeNull()
  })
})
