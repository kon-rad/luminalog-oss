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
  it('treats an absent customer as absent only when the project is reachable', async () => {
    const request = vi.fn().mockResolvedValueOnce({ ok: false, status: 404 }).mockResolvedValueOnce({ ok: true, status: 200, json: async () => ({ items: [] }) }) as unknown as typeof fetch
    expect(await markRevenueCatAccountDeleted('user', 'project', 'test-secret', request)).toBe('not_found')
    expect(vi.mocked(request).mock.calls[1][0]).toBe('https://api.revenuecat.com/v2/projects/project/customers?limit=1&search=user')
  })
  it('fails if search finds an unresolved alias', async () => {
    const request = vi.fn().mockResolvedValueOnce({ ok: false, status: 404 }).mockResolvedValueOnce({ ok: true, status: 200, json: async () => ({ items: [{ id: 'alias' }] }) }) as unknown as typeof fetch
    await expect(markRevenueCatAccountDeleted('user', 'project', 'test-secret', request)).rejects.toThrow('identity could not be resolved')
  })
  it('fails closed when the project cannot be verified', async () => {
    const request = vi.fn().mockResolvedValue({ ok: false, status: 404 }) as unknown as typeof fetch
    await expect(markRevenueCatAccountDeleted('user', 'project', 'test-secret', request)).rejects.toThrow('project could not be verified')
  })
  it('propagates provider failure for a durable retry', async () => {
    const request = vi.fn(async () => ({ ok: false, status: 503 })) as unknown as typeof fetch
    await expect(markRevenueCatAccountDeleted('user', 'project', 'test-secret', request)).rejects.toThrow('marking failed')
  })
})
