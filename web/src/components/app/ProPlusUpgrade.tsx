'use client'

import { useSession } from '@/lib/session/session-context'
import { useEntitlement } from '@/lib/billing/useEntitlement'
import { BILLING_ENABLED } from '@/lib/billing/revenuecat'
import { manageDestination } from '@/lib/billing/manage'
import { useProPlusAvailable } from '@/lib/billing/proPlus'
import SubscribeButton from '@/components/app/SubscribeButton'

// The one place that offers Pro Plus inside the app.
//
// Renders nothing unless the RevenueCat offering actually contains a Pro Plus
// package, so the option cannot appear before the product exists. Nothing here
// states a price: checkout shows the store's own.
//
// How the move happens depends on where the person is billed, the same routing
// SubscriptionCard uses for "Manage":
//   not subscribed        -> in-page checkout for Pro Plus
//   Pro, billed on web    -> the billing portal, where a plan is changed
//   Pro, billed by Apple  -> the iPhone app (a browser cannot change an App
//                            Store subscription, and a web checkout would
//                            bill a second subscription on top of it)
//   Pro, granted directly -> nothing to change, so nothing is shown
export default function ProPlusUpgrade({ successPath = '/settings' }: { successPath?: string }) {
  const { uid } = useSession()
  const ent = useEntitlement(BILLING_ENABLED ? uid : null)
  const available = useProPlusAvailable(BILLING_ENABLED ? uid : null)

  if (!BILLING_ENABLED || !available) return null
  if (ent.status === 'loading' || ent.tier === 'pro_plus') return null

  if (ent.status === 'inactive') {
    return <SubscribeButton plan="$rc_monthly" tier="pro_plus" label="Get Pro Plus" successPath={successPath} />
  }

  const destination = manageDestination(ent.status, ent.store, ent.managementURL)
  if (destination.kind === 'portal') {
    return (
      <a href={destination.url} className="text-sm font-semibold" style={{ color: 'var(--accent)' }}>
        Upgrade to Pro Plus
      </a>
    )
  }
  if (destination.kind === 'appStore') {
    return (
      <p className="text-sm" style={{ color: 'var(--text2)' }}>
        To move to Pro Plus, open Argo on your iPhone. Your subscription is billed by Apple, so the
        change is made there.
      </p>
    )
  }
  return null
}
