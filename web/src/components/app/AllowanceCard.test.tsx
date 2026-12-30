// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import type { CreditsSummary } from '@/lib/credits/api'

const fetchCredits = vi.fn()
const fetchCreditsUsage = vi.fn()
vi.mock('@/lib/session/session-context', () => ({ useSession: () => ({ uid: 'alice' }) }))
vi.mock('@/lib/credits/api', () => ({
  fetchCredits: () => fetchCredits(),
  fetchCreditsUsage: (opts: unknown) => fetchCreditsUsage(opts),
}))

import AllowanceCard from './AllowanceCard'

const pro: CreditsSummary = {
  tier: 'pro',
  allowanceCredits: 2000,
  usedCredits: 412.5,
  remainingCredits: 1587.5,
  userUsedCredits: 300.25,
  backgroundUsedCredits: 112.25,
  backgroundReserveCredits: 300,
  periodStartMs: Date.UTC(2026, 11, 15, 12),
  resetsAtMs: Date.UTC(2027, 0, 15, 12),
  catalog: { pro: { allowanceCredits: 2000 }, pro_plus: { allowanceCredits: 6000 } },
}

beforeEach(() => { fetchCredits.mockReset(); fetchCreditsUsage.mockReset().mockResolvedValue({items:[],nextBefore:null}) })
afterEach(cleanup)

describe('AllowanceCard', () => {
  it('shows the meter, the split and the reset date for a Pro account', async () => {
    fetchCredits.mockResolvedValue(pro)
    render(<AllowanceCard />)

    await waitFor(() => expect(screen.getByText('1,587.5 credits left')).toBeTruthy())
    expect(screen.getByText('2,000 monthly · 0 purchased')).toBeTruthy()
    expect(screen.getByText(/Argo Pro\./)).toBeTruthy()
    expect(screen.getByText(/Resets on January 15, 2027\./)).toBeTruthy()
    expect(screen.getByText(/Only monthly credits reset\./)).toBeTruthy()
    expect(screen.getByText('You asked').nextElementSibling?.textContent).toBe('300.25 credits')
    expect(screen.getByText('Automatic', {selector:'dt'}).nextElementSibling?.textContent).toBe('112.25 credits')
    expect(screen.getByRole('progressbar').getAttribute('aria-valuenow')).toBe('21')
  })

  it.each([
    [60, 540, 0, /running low/],
    [61, 539, 0, /never expire/],
    [100, 600, 100, /Only requests you start/],
  ] as const)('distinguishes %s remaining from monthly capacity', async (remainingCredits, usedCredits, purchasedCredits, message) => {
    fetchCredits.mockResolvedValue({...pro, allowanceCredits: 600, remainingCredits, usedCredits, purchasedCredits})
    render(<AllowanceCard />)
    expect(await screen.findByText(message)).toBeTruthy()
    expect(screen.queryByText(/without deductions/)).toBeNull()
  })

  it('names the Max tier', async () => {
    fetchCredits.mockResolvedValue({ ...pro, tier: 'pro_plus', allowanceCredits: 6000, remainingCredits: 5587.5 })
    render(<AllowanceCard />)
    await waitFor(() => expect(screen.getByText(/Argo Max\./)).toBeTruthy())
    expect(screen.getByText('6,000 monthly · 0 purchased')).toBeTruthy()
  })

  it('B05 keeps zero and unavailable balances usable',async()=>{
    fetchCredits.mockResolvedValueOnce({...pro,tier:'free',remainingCredits:0}).mockResolvedValueOnce(null)
    render(<AllowanceCard/>)
    expect(await screen.findByText('0 credits left')).toBeTruthy()
    expect(screen.getByText(/Keep writing in your journal/)).toBeTruthy()
    fireEvent.click(screen.getByText('Refresh'))
    expect(await screen.findByText(/Balance unavailable/)).toBeTruthy()
  })

  it('B04 reads measured usage without a wallet and persists the automatic preference',async()=>{
    fetchCreditsUsage.mockResolvedValue({items:[],nextBefore:null,measuredPeriod:{manual:1,automatic:2,endMs:1800000000000,startMs:1798000000000}})
    const view=render(<AllowanceCard/>)
    expect(await screen.findByText(/3 credits used/)).toBeTruthy()
    expect(screen.getByText(/Pro 600 .* Max 2,200/)).toBeTruthy()
    expect(screen.queryByText(/running low/)).toBeNull()
    expect(fetchCredits).not.toHaveBeenCalled()
    fireEvent.click(screen.getByRole('checkbox'))
    view.unmount()
    render(<AllowanceCard/>)
    expect((await screen.findByRole('checkbox') as HTMLInputElement).checked).toBe(false)
  })

  it('loads the usage list on open, and pages with nextBefore', async () => {
    fetchCredits.mockResolvedValue(pro)
    fetchCreditsUsage
      .mockResolvedValueOnce({
        items: [
          { id: 'a', atMs: Date.UTC(2026, 11, 15, 12), feature: 'chat', origin: 'user', credits: 1.22, model: 'm' },
          { id: 'b', atMs: Date.UTC(2026, 11, 15, 11), feature: 'summary', origin: 'background', credits: 0.4, model: null },
        ],
        nextBefore: 1765790000000,
      })
      .mockResolvedValueOnce({
        items: [{ id: 'c', atMs: Date.UTC(2026, 11, 14, 12), feature: 'entry_map', origin: 'user', credits: 3, model: 'm' }],
        nextBefore: null,
      })
    render(<AllowanceCard />)

    await waitFor(() => expect(screen.getByText('Chat')).toBeTruthy())
    expect(screen.getByText('Summary (automatic)')).toBeTruthy()
    expect(screen.getByText('1.22')).toBeTruthy()
    expect(fetchCreditsUsage).toHaveBeenLastCalledWith({ limit: 50, before: undefined })

    fireEvent.click(screen.getByRole('button', { name: 'Show more' }))
    await waitFor(() => expect(screen.getByText('Entry map')).toBeTruthy())
    expect(fetchCreditsUsage).toHaveBeenLastCalledWith({ limit: 50, before: 1765790000000 })
    expect(screen.getByText('Chat')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Show more' })).toBeNull()
  })

  it('offers a retry when the usage list fails, and says so when there is no usage', async () => {
    fetchCredits.mockResolvedValue(pro)
    fetchCreditsUsage.mockRejectedValueOnce(new Error('500')).mockResolvedValueOnce({ items: [], nextBefore: null })
    render(<AllowanceCard />)


    await waitFor(() => expect(screen.getByRole('alert').textContent).toBe('Could not load usage.'))
    fireEvent.click(screen.getByRole('button', { name: 'Retry' }))
    await waitFor(() => expect(screen.getByText('No AI use recorded this month yet.')).toBeTruthy())
  })
})
