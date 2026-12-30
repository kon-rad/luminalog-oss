import type { Metadata } from 'next'
import Navbar from '@/components/Navbar'
import ColophonEndpiece from '@/components/ColophonEndpiece'
import SubscribeButton from '@/components/app/SubscribeButton'
import { APP_STORE_URL } from '@/lib/appStore'

import ListPrice from '@/components/app/ListPrice'

export const metadata: Metadata = {
  title: 'Pricing, Argo',
  description:
    'Argo Pro is USD 8.99/month with 600 AI credits. Argo Max is USD 24.99/month with 2,200. Local prices appear before checkout. Journaling is free.',
}

const FREE: string[] = [
  '30 welcome AI credits, then 10 per active month for manual requests',
  'Unlimited journal entries, on web and iOS',
  'Photos, video and audio, encrypted before they leave your device',
  'Keyword search across everything you have written',
  'Your On-Chain Soul: every 750-word day becomes a star',
]

const PRO: string[] = [
  '600 AI credits / month',
  'Chat with your whole journal',
  'Daily insights and reflections drawn from your entries',
  'Daily prompts written for where you actually are',
  'Semantic search: find it by what you meant, not what you typed',
  'The cognitive map of your themes over time',
]

const PRO_PLUS: string[] = [
  '2,200 AI credits / month',
  'Everything in Argo Pro',
  'More credits for voice calls, handwriting and transcription',
]

const HOW_CREDITS_WORK: string[] = [
  'Argo currently tracks AI use without deducting credits. You can keep using AI at zero.',
  'Unused monthly credits reset each billing cycle. Purchased credits never expire, even if you return to Free.',
  'Automatic processing uses monthly credits too. Only requests you start can use purchased credits.',
  'One-time packs cost USD 4.99 for 300 credits or USD 14.99 for 1,000 credits before local pricing.',
  'Manage your subscription through the original store. Legacy plans continue through their paid-through date, then return to Free.',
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
            Go deeper with Argo
          </h1>
          <p style={{ marginTop: 14, fontSize: 17, color: 'var(--text2)', maxWidth: 560, margin: '14px auto 0' }}>
            Ask questions about your past, turn recordings into text and spot patterns in your journal. One account across web and iOS. Prices below are in USD. Local prices appear before checkout where purchases are available.
          </p>
        </header>

        <div
          style={{
            display: 'grid',
            gap: 24,
            gridTemplateColumns: 'repeat(auto-fit, minmax(min(100%, 290px), 1fr))',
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
            <p className="serif" style={{ marginTop: 22, fontSize: 30, fontWeight: 600 }}>
              <ListPrice amount={0} />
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
              For regular chats, reflections and journal search.
            </p>
            <p className="serif" style={{ marginTop: 22, fontSize: 30, fontWeight: 600 }}>
              <ListPrice amount={8.99} />
              <span style={{ fontSize: 17, fontWeight: 400, color: 'var(--text2)' }}> / month</span>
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
              <SubscribeButton plan="$rc_monthly" label="Choose a plan in Settings" />

            </div>

            <p style={{ marginTop: 20, fontSize: 14, color: 'var(--text2)', lineHeight: 1.55 }}>
              Prefer the App Store?{' '}
              <a href={APP_STORE_URL} target="_blank" rel="noopener" style={{ textDecoration: 'underline' }}>
                Download Argo
              </a>{' '}
              and subscribe there. Either way it unlocks both.
            </p>
          </section>

          {/* Max */}
          <section
            style={{
              borderRadius: 24,
              border: '1px solid var(--hairline2)',
              padding: '34px 30px',
            }}
          >
            <h2 className="serif" style={{ fontSize: 24, fontWeight: 600 }}>
              Argo Max
            </h2>
            <p style={{ marginTop: 10, fontSize: 15, color: 'var(--text2)' }}>
              The same private AI, with 2,200 monthly credits for longer conversations.
            </p>
            <p className="serif" style={{ marginTop: 22, fontSize: 30, fontWeight: 600 }}>
              <ListPrice amount={24.99} />
              <span style={{ fontSize: 17, fontWeight: 400, color: 'var(--text2)' }}> / month</span>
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
              <SubscribeButton plan="$rc_monthly" tier="pro_plus" label="Choose a plan in Settings" />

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
