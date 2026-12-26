'use client'

import { BILLING_ENABLED, getPurchases } from '@/lib/billing/revenuecat'
import { useState } from 'react'
import { useSession } from '@/lib/session/session-context'
import { useCredits } from '@/lib/credits/useCredits'
import { fetchCreditsUsage, type CreditsSummary, type CreditsUsageItem } from '@/lib/credits/api'
import { featureLabel, formatCredits, formatResetDate, tierName, usedPercent } from '@/lib/credits/format'

// Settings > AI allowance.
//
// Every number comes from the server (GET /v1/credits); nothing about tiers or
// allowances is compiled into the web app. The card exists only for an account
// the server reports as `pro` or `pro_plus`. On the free tier, while loading,
// and whenever the request fails (including a 404 from a server that predates
// the endpoint) it renders nothing at all.
export default function AllowanceCard() {
  const { uid } = useSession()
  const credits = useCredits(uid)
  if (!credits || (credits.tier === 'free' && !credits.allowanceCredits && !credits.remainingCredits)) return null
  return <AllowanceDetails credits={credits} />
}

export function AllowanceDetails({ credits }: { credits: CreditsSummary }) {
  const resetDate = formatResetDate(credits.resetsAtMs)
  const percent = usedPercent(credits.usedCredits, credits.allowanceCredits)
  const exhausted = credits.remainingCredits <= 0

  return (
    <section className="card flex flex-col gap-3 p-4" aria-labelledby="allowance-title">
      <h2 id="allowance-title" className="text-sm font-semibold uppercase tracking-wide" style={{ color: 'var(--text2)' }}>
        AI allowance
      </h2>

      <div className="flex items-baseline justify-between gap-3">
        <p className="serif text-xl font-semibold" style={{ color: 'var(--text)' }}>
          {formatCredits(credits.remainingCredits)} credits left
        </p>
        <p className="text-sm" style={{ color: 'var(--text2)' }}>
          {formatCredits(credits.allowanceCredits)} monthly · {formatCredits(credits.purchasedCredits ?? 0)} purchased
        </p>
      </div>

      <CreditPacks />
      <div
        role="progressbar"
        aria-label="AI allowance used this month"
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={Math.round(percent)}
        className="h-2 w-full overflow-hidden rounded-full"
        style={{ background: 'var(--surfaceAlt)' }}
      >
        <div
          className="h-full rounded-full"
          style={{ width: `${percent}%`, background: exhausted ? 'var(--danger)' : 'var(--accent)' }}
        />
      </div>

      <p className="text-sm" style={{ color: 'var(--text2)' }}>
        {tierName(credits.tier)}.{' '}
        {resetDate ? `Resets on ${resetDate}.` : 'Resets each month.'} Only monthly credits reset.
      </p>

      <dl className="grid grid-cols-2 gap-3">
        <div className="rounded-btn p-3" style={{ background: 'var(--surfaceAlt)' }}>
          <dt className="text-xs" style={{ color: 'var(--text2)' }}>You asked</dt>
          <dd className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            {formatCredits(credits.userUsedCredits)} credits
          </dd>
        </div>
        <div className="rounded-btn p-3" style={{ background: 'var(--surfaceAlt)' }}>
          <dt className="text-xs" style={{ color: 'var(--text2)' }}>Automatic</dt>
          <dd className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            {formatCredits(credits.backgroundUsedCredits)} credits
          </dd>
        </div>
      </dl>

      <p className="text-sm" style={{ color: 'var(--text2)' }}>
        Chat, voice, handwriting and automatic processing all draw from this allowance. AI you run
        with your own API key does not use credits.
      </p>

      <UsageList />
    </section>
  )
}

type UsageState =
  | { status: 'closed' }
  | { status: 'loading'; items: CreditsUsageItem[] }
  | { status: 'ready'; items: CreditsUsageItem[]; nextBefore: number | null }
  | { status: 'error'; items: CreditsUsageItem[]; before?: number }

const PAGE_SIZE = 50
const usageTime = new Intl.DateTimeFormat('en-US', { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' })

/** Recent metered calls, fetched only when opened. Shows what was used, never what was said. */
function UsageList() {
  const [state, setState] = useState<UsageState>({ status: 'closed' })

  async function load(items: CreditsUsageItem[], before?: number) {
    setState({ status: 'loading', items })
    try {
      const page = await fetchCreditsUsage({ limit: PAGE_SIZE, before })
      setState({ status: 'ready', items: [...items, ...page.items], nextBefore: page.nextBefore })
    } catch {
      setState({ status: 'error', items, before })
    }
  }

  if (state.status === 'closed') {
    return (
      <button
        type="button"
        onClick={() => void load([])}
        className="self-start text-sm font-semibold"
        style={{ color: 'var(--accent)' }}
      >
        Show recent usage
      </button>
    )
  }

  return (
    <div className="flex flex-col gap-2">
      <h3 className="text-sm font-semibold" style={{ color: 'var(--text)' }}>Recent usage</h3>
      {state.items.length > 0 && (
        <ul className="flex flex-col">
          {state.items.map(item => (
            <li
              key={item.id}
              className="flex items-center justify-between gap-3 border-b py-2 text-sm"
              style={{ borderColor: 'var(--hairline2)' }}
            >
              <span className="flex min-w-0 flex-col">
                <span style={{ color: 'var(--text)' }}>
                  {featureLabel(item.feature)}
                  {item.origin === 'background' ? ' (automatic)' : ''}
                </span>
                <span className="text-xs" style={{ color: 'var(--text2)' }}>{usageTime.format(new Date(item.atMs))}</span>
              </span>
              <span className="shrink-0 font-semibold" style={{ color: 'var(--text)' }}>{formatCredits(item.credits)}</span>
            </li>
          ))}
        </ul>
      )}
      {state.status === 'ready' && state.items.length === 0 && (
        <p className="text-sm" style={{ color: 'var(--text2)' }}>No AI use recorded this month yet.</p>
      )}
      {state.status === 'loading' && <p role="status" className="text-sm" style={{ color: 'var(--text2)' }}>Loading...</p>}
      {state.status === 'error' && (
        <div className="flex items-center gap-3">
          <p role="alert" className="text-sm" style={{ color: 'var(--danger)' }}>Could not load usage.</p>
          <button
            type="button"
            onClick={() => void load(state.items, state.before)}
            className="text-sm font-semibold"
            style={{ color: 'var(--accent)' }}
          >
            Retry
          </button>
        </div>
      )}
      {state.status === 'ready' && state.nextBefore !== null && (
        <button
          type="button"
          onClick={() => void load(state.items, state.nextBefore ?? undefined)}
          className="self-start text-sm font-semibold"
          style={{ color: 'var(--accent)' }}
        >
          Show more
        </button>
      )}
    </div>
  )
}

function CreditPacks() {
  const { uid } = useSession()
  const [busy, setBusy] = useState(false)
  const [message, setMessage] = useState('')
  if (!uid || !BILLING_ENABLED) return null
  async function buy(sku: string) {
    if (!uid || busy) return
    setBusy(true)
    setMessage('')
    try {
      const purchases = await getPurchases(uid)
      const offering = (await purchases.getOfferings()).all['ai_packs']
      const pkg = offering?.availablePackages.find(item => item.webBillingProduct?.identifier === sku)
      if (!pkg) { setMessage('This pack is unavailable on the web.'); return }
      await purchases.purchase({ rcPackage: pkg })
      setMessage('Purchase received. Refresh after confirmation to see your balance.')
    } catch {
      setMessage('Purchase unconfirmed. Check your balance before retrying.')
    } finally {
      setBusy(false)
    }
  }
  return <div className="flex flex-wrap gap-3">
    <p className="w-full text-sm">One-time packs never expire. Only manual requests use them after your monthly allowance.</p>
    <button className="min-h-11 underline" disabled={busy} onClick={() => buy('com.luminalog.ai.300')}>Add 300 credits · USD 4.99</button>
    <button className="min-h-11 underline" disabled={busy} onClick={() => buy('com.luminalog.ai.1000')}>Add 1,000 credits · USD 14.99</button>
    {message && <p role="status">{message}</p>}
  </div>
}
