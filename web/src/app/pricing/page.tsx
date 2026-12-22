import type { Metadata } from 'next'
import Navbar from '@/components/Navbar'
import ColophonEndpiece from '@/components/ColophonEndpiece'
import SubscribeButton from '@/components/app/SubscribeButton'
import { APP_STORE_URL } from '@/lib/appStore'

// Public plans page (design §2). One price everywhere, web and iOS, per
// docs/PRICING.md: web sales keep the Apple-cut savings as margin rather than
// undercutting the App Store, so there is no "cheaper on the web" story to tell.
//
// Two paid plans: Argo Pro and Argo Pro Plus. They unlock the same features and
// differ only in the monthly AI credit allowance (2,000 and 6,000). The numbers
// here must match the server catalog in server/src/services/credits/catalog.ts.
//
// The checkout buttons render only when NEXT_PUBLIC_BILLING_ENABLED is true (see
// SubscribeButton), so until the RevenueCat dashboard is configured this page
// reads as an honest description of the plans with an App Store link.

export const metadata: Metadata = {
  title: 'Pricing, Argo',
  description:
    'Argo Pro is $19.99/month with 2,000 AI credits. Argo Pro Plus is $49.99/month with 6,000. The same price on the web and on iOS. Journaling is free.',
}

const FREE: string[] = [
  'Unlimited journal entries, on web and iOS',
  'Photos, video and audio, encrypted before they leave your device',
  'Keyword search across everything you have written',
  'Your On-Chain Soul: every 750-word day becomes a star',
]

const PRO: string[] = [
  '2,000 AI credits every month',
  'Chat with your whole journal',
  'Daily insights and reflections drawn from your entries',
  'Daily prompts written for where you actually are',
  'Semantic search: find it by what you meant, not what you typed',
  'The cognitive map of your themes over time',
]

const PRO_PLUS: string[] = [
  '6,000 AI credits every month, three times Argo Pro',
  'Everything in Argo Pro',
  'Room for daily voice calls and heavy handwriting or voice transcription',
]

const HOW_CREDITS_WORK: string[] = [
  'Every AI action uses credits: chat, voice calls, transcription, insights and prompts, and the automatic work Argo does on new entries.',
  'One credit is $0.01 of AI use at our list rates. A chat reply costs little; a long voice call or a page of handwriting costs more.',
  'Your allowance resets on your billing date each month. Unused credits do not carry over.',
  'When the allowance runs out, AI pauses until the next reset or until you move to Argo Pro Plus. Writing, reading, search and export keep working.',
  'You can see what used your credits, and switch off automatic processing, in Settings.',
]

const MEMBERSHIP: string[] = [
  'Private AI agent mentorship',
  'Private AI agent chat group',
  'Organized AI agent mastermind groups',
  'Special access to more content',
  'AI kids class: 2x a week, 1 hour online',
]

function Check() {
  return (
    <span aria-hidden="true" style={{ color: 'var(--accent)', marginRight: 10 }}>
      &#10003;
    </span>
  )
}

export default function PricingPage() {
  return (
    <>
      <Navbar />

      <main style={{ maxWidth: 980, margin: '0 auto', padding: '64px 24px 96px' }}>
        <header style={{ textAlign: 'center', marginBottom: 48 }}>
          <h1 className="serif" style={{ fontSize: 44, fontWeight: 600, letterSpacing: '-0.02em' }}>
            One price, everywhere
          </h1>
          <p style={{ marginTop: 14, fontSize: 17, color: 'var(--text2)', maxWidth: 560, margin: '14px auto 0' }}>
            Argo Pro and Argo Pro Plus cost the same whether you subscribe on the web or in the
            app, and unlock the same thing in both places. Subscribe once, it follows you.
          </p>
        </header>

        <div
          style={{
            display: 'grid',
            gap: 24,
            gridTemplateColumns: 'repeat(auto-fit, minmax(300px, 1fr))',
            alignItems: 'start',
          }}
        >
          {/* Free */}
          <section
            style={{
              borderRadius: 24,
              border: '1px solid var(--hairline2)',
              padding: '34px 30px',
            }}
          >
            <h2 className="serif" style={{ fontSize: 24, fontWeight: 600 }}>
              Free
            </h2>
            <p style={{ marginTop: 10, fontSize: 15, color: 'var(--text2)' }}>
              The journal itself, with no time limit and no entry cap.
            </p>
            <p className="serif" style={{ marginTop: 22, fontSize: 40, fontWeight: 600 }}>
              $0
            </p>
            <ul style={{ marginTop: 26, display: 'grid', gap: 12, fontSize: 15, lineHeight: 1.5 }}>
              {FREE.map((line) => (
                <li key={line} style={{ display: 'flex', alignItems: 'flex-start' }}>
                  <Check />
                  <span>{line}</span>
                </li>
              ))}
            </ul>
          </section>

          {/* Pro */}
          <section
            style={{
              borderRadius: 24,
              border: '1px solid var(--accent)',
              padding: '34px 30px',
              position: 'relative',
            }}
          >
            <h2 className="serif" style={{ fontSize: 24, fontWeight: 600 }}>
              Argo Pro
            </h2>
            <p style={{ marginTop: 10, fontSize: 15, color: 'var(--text2)' }}>
              A private AI built from your own life, and it remembers all of it.
            </p>
            <p className="serif" style={{ marginTop: 22, fontSize: 40, fontWeight: 600 }}>
              $19.99
              <span style={{ fontSize: 17, fontWeight: 400, color: 'var(--text2)' }}> / month</span>
            </p>
            <p style={{ marginTop: 6, fontSize: 14, color: 'var(--text2)' }}>
              or $199.99 a year, which works out to two months free
            </p>

            <ul style={{ marginTop: 26, display: 'grid', gap: 12, fontSize: 15, lineHeight: 1.5 }}>
              {PRO.map((line) => (
                <li key={line} style={{ display: 'flex', alignItems: 'flex-start' }}>
                  <Check />
                  <span>{line}</span>
                </li>
              ))}
            </ul>

            <p
              style={{
                marginTop: 26,
                fontSize: 12,
                fontWeight: 700,
                letterSpacing: '0.08em',
                textTransform: 'uppercase',
                color: 'var(--text3)',
              }}
            >
              Also included in your membership
            </p>
            <ul style={{ marginTop: 12, display: 'grid', gap: 12, fontSize: 15, lineHeight: 1.5 }}>
              {MEMBERSHIP.map((line) => (
                <li key={line} style={{ display: 'flex', alignItems: 'flex-start' }}>
                  <Check />
                  <span>{line}</span>
                </li>
              ))}
            </ul>

            <div style={{ marginTop: 30, display: 'grid', gap: 12, justifyItems: 'start' }}>
              <SubscribeButton plan="$rc_monthly" label="Subscribe monthly" />
              <SubscribeButton
                plan="$rc_annual"
                label="Subscribe yearly and save"
                className="text-sm underline"
              />
            </div>

            <p style={{ marginTop: 20, fontSize: 14, color: 'var(--text2)', lineHeight: 1.55 }}>
              Prefer the App Store?{' '}
              <a href={APP_STORE_URL} target="_blank" rel="noopener" style={{ textDecoration: 'underline' }}>
                Download Argo
              </a>{' '}
              and subscribe there. Either way it unlocks both.
            </p>
          </section>

          {/* Pro Plus */}
          <section
            style={{
              borderRadius: 24,
              border: '1px solid var(--hairline2)',
              padding: '34px 30px',
            }}
          >
            <h2 className="serif" style={{ fontSize: 24, fontWeight: 600 }}>
              Argo Pro Plus
            </h2>
            <p style={{ marginTop: 10, fontSize: 15, color: 'var(--text2)' }}>
              The same private AI, with three times the room to use it.
            </p>
            <p className="serif" style={{ marginTop: 22, fontSize: 40, fontWeight: 600 }}>
              $49.99
              <span style={{ fontSize: 17, fontWeight: 400, color: 'var(--text2)' }}> / month</span>
            </p>
            <p style={{ marginTop: 6, fontSize: 14, color: 'var(--text2)' }}>
              or $499.99 a year, which works out to two months free
            </p>

            <ul style={{ marginTop: 26, display: 'grid', gap: 12, fontSize: 15, lineHeight: 1.5 }}>
              {PRO_PLUS.map((line) => (
                <li key={line} style={{ display: 'flex', alignItems: 'flex-start' }}>
                  <Check />
                  <span>{line}</span>
                </li>
              ))}
            </ul>

            <div style={{ marginTop: 30, display: 'grid', gap: 12, justifyItems: 'start' }}>
              <SubscribeButton plan="$rc_monthly" tier="pro_plus" label="Subscribe monthly" />
              <SubscribeButton
                plan="$rc_annual"
                tier="pro_plus"
                label="Subscribe yearly and save"
                className="text-sm underline"
              />
            </div>
          </section>
        </div>

        <section style={{ marginTop: 56, maxWidth: 680, marginLeft: 'auto', marginRight: 'auto' }}>
          <h2 className="serif" style={{ fontSize: 26, fontWeight: 600, textAlign: 'center' }}>
            How AI credits work
          </h2>
          <ul style={{ marginTop: 22, display: 'grid', gap: 12, fontSize: 15, lineHeight: 1.55 }}>
            {HOW_CREDITS_WORK.map((line) => (
              <li key={line} style={{ display: 'flex', alignItems: 'flex-start' }}>
                <Check />
                <span>{line}</span>
              </li>
            ))}
          </ul>
        </section>

        <p
          style={{
            marginTop: 44,
            textAlign: 'center',
            fontSize: 14,
            color: 'var(--text2)',
            maxWidth: 620,
            marginLeft: 'auto',
            marginRight: 'auto',
            lineHeight: 1.6,
          }}
        >
          Cancel whenever you like. Your entries are yours: they stay readable, exportable and
          encrypted whether or not you subscribe.
        </p>

        <ColophonEndpiece />
      </main>
    </>
  )
}
