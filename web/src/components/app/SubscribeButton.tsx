'use client'

import { BILLING_ENABLED } from '@/lib/billing/revenuecat'

// Always check existing store ownership in Settings before offering checkout.
export default function SubscribeButton({
  label,
}: {
  label: string
  plan: '$rc_monthly'
  tier?: 'pro_plus'
}) {
  return BILLING_ENABLED ? (
    <a className="btn-amber" href="/settings#billing">
      {label}
    </a>
  ) : null
}
