'use client'

import { useState, useEffect, useRef } from 'react'
import { useSession } from '@/lib/session/session-context'
import { BILLING_ENABLED } from '@/lib/billing/revenuecat'
import { automaticEnabled, setAutomatic } from '@/lib/credits/automatic'
import {
  fetchCredits,
  fetchCreditsUsage,
  type CreditsSummary,
  type CreditsUsageItem,
  type CreditsUsagePage,
} from '@/lib/credits/api'
import { featureLabel, formatCredits, formatResetDate, tierName, usedPercent } from '@/lib/credits/format'

export default function AllowanceCard({ compact = false }: { compact?: boolean }) {
  const { uid } = useSession()
  const [revision, setRevision] = useState(0)
  useEffect(() => {
    const refresh = () => setRevision((value) => value + 1)
    window.addEventListener('billing-refresh', refresh)
    return () => window.removeEventListener('billing-refresh', refresh)
  }, [])
  return uid ? (
    <UsageList
      key={uid + ':' + revision}
      uid={uid}
      compact={compact}
      refresh={() => setRevision((value) => value + 1)}
    />
  ) : null
}

export function AllowanceDetails({ credits }: { credits: CreditsSummary }) {
  const resetDate = formatResetDate(credits.resetsAtMs)
  const percent = usedPercent(credits.usedCredits, credits.allowanceCredits)
  const exhausted = credits.remainingCredits <= 0
  const packsOnly = (credits.purchasedCredits ?? 0) > 0 && credits.usedCredits >= credits.allowanceCredits
  const low = credits.remainingCredits <= Math.max(1, credits.allowanceCredits * 0.1)

  return (
    <section className="card flex flex-col gap-3 p-4" aria-labelledby="allowance-title">
      <h2
        id="allowance-title"
        className="text-sm font-semibold uppercase tracking-wide"
        style={{ color: 'var(--text2)' }}
      >
        AI allowance
      </h2>

      <div className="flex items-baseline justify-between gap-3">
        <p className="serif text-xl font-semibold" style={{ color: 'var(--text)' }}>
          {formatCredits(credits.remainingCredits)} credits left
        </p>
        <p className="text-sm" style={{ color: 'var(--text2)' }}>
          {formatCredits(credits.allowanceCredits)} {credits.tier === 'free' && credits.allowanceCredits === 30 ? 'welcome' : 'monthly'} · {formatCredits(credits.purchasedCredits ?? 0)}{' '}
          purchased
        </p>
      </div>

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
        {tierName(credits.tier)}. {resetDate ? `Resets on ${resetDate}.` : 'Resets each month.'} Only monthly
        credits reset.
      </p>

      {BILLING_ENABLED && (exhausted || low || packsOnly) && (
        <a className="underline" href="/settings#billing">Review plans and credit packs</a>
      )}
      <dl className="grid grid-cols-2 gap-3">
        <div className="rounded-btn p-3" style={{ background: 'var(--surfaceAlt)' }}>
          <dt className="text-xs" style={{ color: 'var(--text2)' }}>
            You asked
          </dt>
          <dd className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            {formatCredits(credits.userUsedCredits)} credits
          </dd>
        </div>
        <div className="rounded-btn p-3" style={{ background: 'var(--surfaceAlt)' }}>
          <dt className="text-xs" style={{ color: 'var(--text2)' }}>
            Automatic
          </dt>
          <dd className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
            {formatCredits(credits.backgroundUsedCredits)} credits
          </dd>
        </div>
      </dl>

      <p className="text-sm" style={{ color: 'var(--text2)' }}>
        {exhausted
          ? 'Keep writing in your journal for free. Add credits or wait for your next reset.'
          : packsOnly
            ? 'Only requests you start can use purchased credits.'
            : low
              ? 'You’re running low on AI credits. Add credits or wait for your next reset.'
              : 'Purchased credits never expire. Your monthly credits are used first.'}
      </p>
    </section>
  )
}

type UsageState =
  | { status: 'closed' }
  | { status: 'loading'; items: CreditsUsageItem[] }
  | { status: 'ready'; items: CreditsUsageItem[]; nextBefore: number | null }
  | { status: 'error'; items: CreditsUsageItem[]; before?: number }

const PAGE_SIZE = 50
const usageTime = new Intl.DateTimeFormat(undefined, {
  month: 'short',
  day: 'numeric',
  hour: 'numeric',
  minute: '2-digit',
})

function UsageList({ uid, compact, refresh }: { uid: string; compact: boolean; refresh: () => void }) {
  const [state, setState] = useState<UsageState>({ status: 'closed' })
  const [credits, setCredits] = useState<CreditsSummary | null>()
  const [period, setPeriod] = useState<CreditsUsagePage['measuredPeriod']>()
  const [filter, setFilter] = useState('All')
  const [automatic, setEnabled] = useState(() => automaticEnabled(uid))
  const [storageError, setStorageError] = useState(false)
  const loading = useRef(false)
  const mounted = useRef(false)
  useEffect(() => {
    mounted.current = true
    void load([])
    return () => {
      mounted.current = false
    }
  }, [])
  async function load(items: CreditsUsageItem[], before?: number) {
    if (loading.current) return
    let measured = false
    loading.current = true
    setState({ status: 'loading', items })
    try {
      const page = await fetchCreditsUsage({ limit: PAGE_SIZE, before })
      if (!mounted.current) return
      if (before == null) {
        measured = !!page.measuredPeriod
        setPeriod(page.measuredPeriod)
      }
      setState({
        status: 'ready',
        items: [...new Map([...items, ...page.items].map((row) => [row.id, row])).values()],
        nextBefore: page.nextBefore,
      })
    } catch {
      if (mounted.current) setState({ status: 'error', items, before })
    } finally {
      loading.current = false
      if (before == null && mounted.current && !measured) void fetchCredits().then(setCredits)
    }
  }
  const summary = period
    ? formatCredits(period.manual + period.automatic) + ' credits used this month'
    : credits
      ? formatCredits(credits.remainingCredits) + ' credits left'
      : 'AI credits and usage'
  if (compact)
    return (
      <a className="text-sm underline" href="/settings#usage">
        {summary}
      </a>
    )
  if (state.status === 'closed') return null
  return (
    <section id="usage" className="card flex flex-col gap-3 p-4 text-sm" aria-label="AI credits and usage">
      <div className="flex items-center justify-between gap-2">
        <h2 className="serif text-xl font-semibold">AI credits and usage</h2>
        <button type="button" className="min-h-11 underline" onClick={refresh}>
          Refresh
        </button>
      </div>
      {period ? (
        <>
          <p>
            {summary} · {formatCredits(period.manual)} asked · {formatCredits(period.automatic)} automatic
          </p>
          <p>Monthly plans · Pro 600 / Max 2,200 AI credits</p>
          <p>
            We’re tracking usage. No credits are deducted. New month starts {new Date(period.endMs).toLocaleDateString('en-US', {timeZone:'UTC', month:'long',day:'numeric'})} (UTC).
          </p>
        </>
      ) : credits ? (
        <AllowanceDetails credits={credits} />
      ) : credits === null ? (
        <p>Balance unavailable. Refresh to check your AI usage.</p>
      ) : null}
      <label className="flex min-h-11 items-center gap-2">
        <input
          type="checkbox"
          checked={automatic}
          onChange={(e) => {
            try {
              setAutomatic(uid, e.target.checked)
              setEnabled(e.target.checked)
              setStorageError(false)
            } catch {
              setStorageError(true)
            }
          }}
        />
        Automatic processing
      </label>
      {storageError && <p role="alert">Could not save this preference on this device.</p>}
      <div className="flex flex-wrap gap-2">
        {['All', 'Asked', 'Automatic'].map((option) => (
          <button
            type="button"
            key={option}
            className="min-h-11 rounded-btn px-3"
            style={{ background: filter === option ? 'var(--surfaceAlt)' : undefined }}
            aria-pressed={filter === option}
            onClick={() => setFilter(option)}
          >
            {option}
          </button>
        ))}
      </div>
      <div className="flex flex-col gap-2">
        <h3 className="text-sm font-semibold" style={{ color: 'var(--text)' }}>
          Recent usage
        </h3>
        {state.items.length > 0 && (
          <ul className="flex flex-col">
            {state.items
              .filter(
                (item) => filter === 'All' || item.origin === (filter === 'Asked' ? 'user' : 'background'),
              )
              .map((item) => (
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
                    <span className="text-xs" style={{ color: 'var(--text2)' }}>
                      {usageTime.format(new Date(item.atMs))}
                    </span>
                  </span>
                  <span className="shrink-0 font-semibold" style={{ color: 'var(--text)' }}>
                    {formatCredits(item.credits)}
                  </span>
                </li>
              ))}
          </ul>
        )}
        {state.status === 'ready' && state.items.length === 0 && (
          <p className="text-sm" style={{ color: 'var(--text2)' }}>
            No AI use recorded this month yet.
          </p>
        )}
        {state.status === 'loading' && (
          <p role="status" className="text-center text-sm" style={{ color: 'var(--text2)' }}>
            Loading...
          </p>
        )}
        {state.status === 'error' && (
          <div className="flex items-center gap-3">
            <p role="alert" className="text-sm" style={{ color: 'var(--danger)' }}>
              Could not load usage.
            </p>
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
    </section>
  )
}
