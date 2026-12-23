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

beforeEach(() => { fetchCredits.mockReset(); fetchCreditsUsage.mockReset() })
afterEach(cleanup)

/** Let the hook's request settle, then report whether anything was drawn. */
async function settledAndEmpty(container: HTMLElement) {
  await waitFor(() => expect(fetchCredits).toHaveBeenCalled())
  await Promise.resolve()
  return container.innerHTML === ''
}

describe('AllowanceCard', () => {
  it('shows the meter, the split and the reset date for a Pro account', async () => {
    fetchCredits.mockResolvedValue(pro)
    render(<AllowanceCard />)

    await waitFor(() => expect(screen.getByText('1,587.5 credits left')).toBeTruthy())
    expect(screen.getByText('of 2,000 this month')).toBeTruthy()
    expect(screen.getByText(/Argo Pro\./)).toBeTruthy()
    expect(screen.getByText(/Resets on January 15, 2027\./)).toBeTruthy()
    expect(screen.getByText(/Unused credits do not carry over\./)).toBeTruthy()
    expect(screen.getByText('You asked').nextElementSibling?.textContent).toBe('300.25 credits')
    expect(screen.getByText('Automatic').nextElementSibling?.textContent).toBe('112.25 credits')
    expect(screen.getByRole('progressbar').getAttribute('aria-valuenow')).toBe('21')
  })

  it('names the Pro Plus tier', async () => {
    fetchCredits.mockResolvedValue({ ...pro, tier: 'pro_plus', allowanceCredits: 6000, remainingCredits: 5587.5 })
    render(<AllowanceCard />)
    await waitFor(() => expect(screen.getByText(/Argo Pro Plus\./)).toBeTruthy())
    expect(screen.getByText('of 6,000 this month')).toBeTruthy()
  })

  it('renders nothing on the free tier', async () => {
    fetchCredits.mockResolvedValue({ ...pro, tier: 'free', allowanceCredits: 0, usedCredits: 0, remainingCredits: 0, periodStartMs: null, resetsAtMs: null })
    const { container } = render(<AllowanceCard />)
    expect(await settledAndEmpty(container)).toBe(true)
  })

  it('renders nothing when the server could not answer (failure or an older server)', async () => {
    fetchCredits.mockResolvedValue(null)
    const { container } = render(<AllowanceCard />)
    expect(await settledAndEmpty(container)).toBe(true)
  })

  it('renders nothing while the request is in flight', () => {
    fetchCredits.mockReturnValue(new Promise(() => {}))
    const { container } = render(<AllowanceCard />)
    expect(container.innerHTML).toBe('')
  })

  it('loads the usage list only when asked, and pages with nextBefore', async () => {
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

    const show = await screen.findByRole('button', { name: 'Show recent usage' })
    expect(fetchCreditsUsage).not.toHaveBeenCalled()
    fireEvent.click(show)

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

    fireEvent.click(await screen.findByRole('button', { name: 'Show recent usage' }))
    await waitFor(() => expect(screen.getByRole('alert').textContent).toBe('Could not load usage.'))
    fireEvent.click(screen.getByRole('button', { name: 'Retry' }))
    await waitFor(() => expect(screen.getByText('No AI use recorded this month yet.')).toBeTruthy())
  })
})
