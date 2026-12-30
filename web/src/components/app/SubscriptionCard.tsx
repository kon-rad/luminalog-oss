'use client'

import { useEffect, useRef, useState } from 'react'
import { ErrorCode, type CustomerInfo, type Package } from '@revenuecat/purchases-js'
import { useSession } from '@/lib/session/session-context'
import { BILLING_ENABLED, withCustomer } from '@/lib/billing/revenuecat'
import { manageDestination } from '@/lib/billing/manage'
import { monthlyPlans, packs, plans } from '@/lib/billing/proPlus'

export default function SubscriptionCard() {
  const { uid } = useSession()
  return uid && BILLING_ENABLED ? <Billing key={uid} uid={uid} /> : null
}

function Billing({ uid }: { uid: string }) {
  const [customer, setCustomer] = useState<CustomerInfo>()
  const [products, setProducts] = useState<Package[]>([])
  const [pending, setPending] = useState(false)
  const [busy, setBusy] = useState(true)
  const [notice, setNotice] = useState('')
  const mounted = useRef(false)
  const active = customer?.entitlements.active
  const paid = active?.pro_plus ?? active?.pro
  const legacy =
    paid && ['com.luminalog.pro.monthly', 'com.luminalog.pro.yearly'].includes(paid.productIdentifier)
  const destination = manageDestination(
    paid ? 'active' : 'inactive',
    paid?.store ?? 'unknown',
    customer?.managementURL ?? null,
  )

  async function refresh(restore = false) {
    setBusy(true)
    setNotice('')
    setProducts([])
    setCustomer(undefined)
    try {
      await withCustomer(uid, async (sdk) => {
        if (!mounted.current) return
        const info = await sdk.getCustomerInfo()
        if (!mounted.current) return
        setCustomer(info)
        if (restore) {
          window.dispatchEvent(new Event('billing-refresh'))
          setNotice(
            'Purchases refreshed for this account. To restore an Apple purchase, use Restore Purchases in Argo on your iPhone, then refresh here.',
          )
        }
        const { all } = await sdk.getOfferings()
        const subscriptions = monthlyPlans(all.journal_v2)
        const extras =
          all.ai_packs?.availablePackages.filter((item) =>
            Object.hasOwn(packs, item.webBillingProduct.identifier),
          ) ?? []
        setProducts([...subscriptions, ...extras])
        setPending(false)
      })
    } catch {
      setNotice('Could not check all purchases or prices. Try refreshing.')
    } finally {
      setBusy(false)
    }
  }

  useEffect(() => {
    mounted.current = true
    void refresh()
    return () => {
      mounted.current = false
    }
  }, [uid])

  async function buy(item: Package) {
    if (busy || pending) return
    setBusy(true)
    setNotice('')
    const sku = item.webBillingProduct.identifier
    const isPack = Object.hasOwn(packs, sku)
    try {
      await withCustomer(uid, async (sdk) => {
        const info = await sdk.getCustomerInfo()
        if (!mounted.current) return
        if (!isPack && (info.entitlements.active.pro || info.entitlements.active.pro_plus)) {
          setCustomer(info)
          setNotice('You already have a subscription. Manage it with your original store.')
          return
        }
        const result = await sdk.purchase({ rcPackage: item })
        if (!mounted.current) return
        setCustomer(result.customerInfo)
        setPending(
          isPack ||
            !(
              result.customerInfo.entitlements.active.pro || result.customerInfo.entitlements.active.pro_plus
            ),
        )
        const ent = result.customerInfo.entitlements.active
        setNotice(
          !isPack && (ent.pro || ent.pro_plus)
            ? 'Subscription confirmed. Your allowance may take a moment to update.'
            : 'Confirmation pending. Refresh purchases before trying again.',
        )
        window.dispatchEvent(new Event('billing-refresh'))
      })
    } catch (error) {
      const code = (error as { errorCode?: number })?.errorCode
      setPending(code !== ErrorCode.UserCancelledError)
      setNotice(
        code === ErrorCode.UserCancelledError
          ? 'Checkout cancelled.'
          : code === ErrorCode.PaymentPendingError
            ? 'Payment pending. Refresh before trying again.'
            : 'Purchase unconfirmed. Refresh purchases before retrying.',
      )
    } finally {
      setBusy(false)
    }
  }

  return (
    <section id="billing" aria-label="Billing" className="card flex flex-col gap-3 p-4 text-sm">
      <h2 className="serif text-xl font-semibold">Your plan</h2>
      {!paid && !busy && <p>Already subscribed through Apple? Use Restore Purchases on your iPhone with the same Argo account, then refresh purchases here. <a className="underline" href="#transfer">Export your journal</a> without buying a plan.</p>}
      {busy && (
        <p role="status" className="text-center">
          Checking purchases…
        </p>
      )}
      {customer && (
        <>
          <p>
            {active?.pro_plus
              ? 'Argo Max'
              : paid
                ? 'Argo Pro'
                : 'Free · 30 welcome AI credits, then 10 per active month'}
          </p>
          {paid?.productIdentifier === plans.pro && <p>600 AI credits / month</p>}
          {paid?.productIdentifier === plans.pro_plus && <p>2,200 AI credits / month</p>}
          {paid?.expirationDate && (
            <p>
              Paid through {paid.expirationDate.toLocaleDateString()}.
              {legacy &&
                ' This legacy plan returns to Free at expiry. Your journal and purchased credits stay with you.'}
            </p>
          )}
          {destination.kind === 'portal' && (
            <a className="underline" href={destination.url}>
              {active?.pro_plus ? 'Manage subscription' : 'Manage subscription or upgrade to Max'}
            </a>
          )}
          {destination.kind === 'appStore' && (
            <a className="underline" href="https://apps.apple.com/account/subscriptions">
              Manage or change your plan in Apple Subscriptions
            </a>
          )}
          {destination.kind === 'notManageable' && (
            <p>
              No online management is available for this plan. Check the original store or contact support.
            </p>
          )}
          {!busy && !paid && !products.some((p) => p.webBillingProduct.identifier === plans.pro) && (
            <p>Monthly plans unavailable. Refresh to try again.</p>
          )}
          {!paid && (
            <OfferPicker items={products.filter(item => !Object.hasOwn(packs, item.webBillingProduct.identifier))}
              disabled={busy || pending} buy={buy} isPack={false} />
          )}
          <OfferPicker items={products.filter(item => Object.hasOwn(packs, item.webBillingProduct.identifier))}
            disabled={busy || pending} buy={buy} isPack />
        </>
      )}
      <button
        type="button"
        className="min-h-11 self-start underline"
        disabled={busy}
        onClick={() => void refresh(true)}
      >
        Restore or refresh purchases
      </button>
      {notice && <p role="status">{notice}</p>}
    </section>
  )
}

function OfferPicker({ items, disabled, buy, isPack }: {
  items: Package[]
  disabled: boolean
  buy: (item: Package) => Promise<void>
  isPack: boolean
}) {
  const [selection, select] = useState('')
  const current = items.find(item => item.webBillingProduct.identifier === selection) ?? items[0]
  if (!current) return null
  const label = (item: Package) => {
    const id = item.webBillingProduct.identifier
    if (isPack) return packs[id as keyof typeof packs].toLocaleString('en-US') + ' credits'
    return id === plans.pro ? 'Argo Pro' : 'Argo Max'
  }
  const price = (item: Package) => item.webBillingProduct.currentPrice.formattedPrice + (isPack ? ' once' : ' / month')
  const title = isPack ? 'Add AI credits' : 'Go deeper with Argo'
  return (
    <section className="grid gap-3 border-t pt-4" style={{borderColor:'var(--hairline)'}} aria-label={title}>
      {!isPack && <div aria-hidden="true" className="h-28 bg-contain bg-center bg-no-repeat" style={{backgroundImage:'url(/argo-voyage.svg)'}} />}
      <h3 className="serif text-2xl font-semibold">{title}</h3>
      <p>{isPack
        ? 'Keep your current plan. Your monthly credits are used first. Only requests you start can use purchased credits.'
        : 'Ask questions about your past, turn recordings into text and spot patterns in your journal.'}</p>
      {items.map(item => {
        const id = item.webBillingProduct.identifier
        const selected = current === item
        return (
          <button type="button" key={id} disabled={disabled} aria-pressed={selected}
            onClick={() => select(id)}
            className="flex min-h-11 flex-wrap items-center justify-between gap-2 rounded-btn border p-3 text-left"
            style={{background:selected?'var(--accentTint)':'var(--surface)',borderColor:selected?'var(--accent)':'var(--hairline)'}}>
            <span><strong>{label(item)}</strong>
              <span className="block">{isPack ? 'Never expires' : (id === plans.pro ? '600' : '2,200') + ' AI credits / month'}</span>
            </span>
            <span>{price(item)}</span>
          </button>
        )
      })}
      <p>{isPack ? 'One-time purchase. No subscription change.'
        : 'Both plans include the same AI features. Automatic processing uses monthly credits too. Unused monthly credits reset each billing cycle.'}</p>
      <button type="button" className="btn-amber min-h-11" disabled={disabled} onClick={() => void buy(current)}>
        {isPack ? 'Add' : 'Choose'} {label(current)} · {price(current)}
      </button>
      <p className="text-center text-xs">{!isPack && 'Renews monthly until canceled. Cancel anytime. '}Secure card checkout with Stripe</p>
    </section>
  )
}
