'use client'

import Link from 'next/link'
import type { AIRefusal } from '@/lib/credits/refusal'
import { formatResetDate } from '@/lib/credits/format'
import SubscribeButton from '@/components/app/SubscribeButton'
import ProPlusUpgrade from '@/components/app/ProPlusUpgrade'

// What a person sees when the server declines an AI request they started
// (HTTP 402). Two cases, both decided by the server:
//
//   pro_required   -> no subscription: the same upsell ProGate shows.
//   allowance_used -> subscribed, but this month's AI allowance is used: when
//                     it resets, an upgrade when the server names one, and the
//                     pointer to using their own AI key.
//
// Background calls never reach this component. `aiRefusal()` returns null for
// them, so an automatic request that is declined stays silent.

interface AIRefusalNoticeProps {
  refusal: AIRefusal
  /** Name of the surface, e.g. "Chat". Used in the upgrade heading. */
  feature?: string
}

export default function AIRefusalNotice({ refusal, feature = 'This feature' }: AIRefusalNoticeProps) {
  if (refusal.kind === 'pro_required') {
    return (
      <div
        role="status"
        className="flex flex-col items-center gap-3 rounded-2xl px-6 py-6 text-center"
        style={{ background: 'var(--surface2, transparent)', border: '1px solid var(--hairline2)' }}
      >
        <p className="serif text-lg font-semibold" style={{ color: 'var(--text)' }}>
          {feature} is part of Argo Pro
        </p>
        <p className="max-w-sm text-sm" style={{ color: 'var(--text2)' }}>
          Your journal stays free. Pro adds the AI that reads it back to you.
        </p>
        <SubscribeButton plan="$rc_monthly" label="Upgrade to Pro" />
        <a href="/pricing" className="text-sm underline" style={{ color: 'var(--text2)' }}>
          See plans
        </a>
      </div>
    )
  }

  const resetDate = formatResetDate(refusal.body.resetsAtMs)
  return (
    <div
      role="status"
      className="flex flex-col items-center gap-3 rounded-2xl px-6 py-6 text-center"
      style={{ background: 'var(--surface2, transparent)', border: '1px solid var(--hairline2)' }}
    >
      <p className="serif text-lg font-semibold" style={{ color: 'var(--text)' }}>
        You have used this month&rsquo;s AI allowance
      </p>
      <p className="max-w-sm text-sm" style={{ color: 'var(--text2)' }}>
        {resetDate
          ? `Your allowance resets on ${resetDate}. Writing and reading your journal are not affected.`
          : 'Your allowance resets at the start of your next monthly period. Writing and reading your journal are not affected.'}
      </p>
      {refusal.body.tier === 'free' && <Link href="/pricing" className="underline">Compare Pro and Max</Link>}
      <Link href="/settings" className="underline">Add credits in Settings</Link>
      {refusal.body.upgradeTier === 'pro_plus' && <ProPlusUpgrade />}
      <Link href="/settings" className="text-sm underline" style={{ color: 'var(--text2)' }}>
        Use your own AI key in Settings
      </Link>
    </div>
  )
}
