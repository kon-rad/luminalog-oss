import { describe, expect, it, vi } from 'vitest'
import { markRevenueCatAccountDeleted } from './revenueCat'

describe('RevenueCat account marking', () => {
  it('updates an existing customer without deleting them', async () => {
    const request = vi.fn(async () => ({ ok: true, status: 200 })) as unknown as typeof fetch
    expect(await markRevenueCatAccountDeleted('user+fixture', 'project', 'test-secret', request)).toBe('marked')
    const [url, options] = vi.mocked(request).mock.calls[0]
    expect(url).toBe('https://api.revenuecat.com/v2/projects/project/customers/user%2Bfixture/attributes')
    expect(options?.method).toBe('POST')
    expect(JSON.parse(String(options?.body))).toEqual({ attributes: [{ name: 'argo_account_status', value: 'deleted' }] })
  })
  it('fails closed when the customer or project is absent', async () => {
    const request = vi.fn(async () => ({ ok: false, status: 404 })) as unknown as typeof fetch
    await expect(markRevenueCatAccountDeleted('user', 'project', 'test-secret', request)).rejects.toThrow('customer or project not found')
  })
  it('propagates provider failure for a durable retry', async () => {
    const request = vi.fn(async () => ({ ok: false, status: 503 })) as unknown as typeof fetch
    await expect(markRevenueCatAccountDeleted('user', 'project', 'test-secret', request)).rejects.toThrow('marking failed')
  })
})
