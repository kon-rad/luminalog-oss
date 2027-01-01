import Link from 'next/link'
import Image from 'next/image'
import Navbar from '@/components/Navbar'
import SocialLinks from '@/components/SocialLinks'

/* ──────────────────────────────────────────────────────────────────────────
 * Shared presentational helpers for the legal pages (/privacy and /terms).
 * Content is intentionally generic and reflects Argo's shipped
 * functionality: AI-assisted journaling in text/voice/video/photo/hand,
 * encrypted storage, third-party AI processing of content you choose to
 * share, a no-training pledge, and App Store subscriptions.
 * ────────────────────────────────────────────────────────────────────────── */

export const LEGAL_UPDATED = 'December 27, 2026'
export const PRIVACY_UPDATED = 'January 1, 2027'

export function LegalLayout({
  title,
  updated,
  children,
}: {
  title: string
  updated: string
  children: React.ReactNode
}) {
  return (
    <>
      <Navbar />
      <main style={{ background: 'var(--bg)' }}>
        {/* Header */}
        <section style={{ borderBottom: '1px solid var(--hairline)', background: 'var(--surfaceAlt)' }}>
          <div className="wrap" style={{ padding: '72px 0 48px', maxWidth: 820 }}>
            <Link href="/" className="eyebrow" style={{ marginBottom: 18 }}>← Back to Argo</Link>
            <h1 className="serif" style={{ marginTop: 14, fontSize: 'clamp(34px,5vw,52px)', fontWeight: 600, letterSpacing: '-0.03em', lineHeight: 1.05, color: 'var(--text)' }}>{title}</h1>
            <p style={{ marginTop: 14, fontSize: 15, color: 'var(--text3)' }}>Last updated: {updated}</p>
          </div>
        </section>

        {/* Body */}
        <section className="wrap" style={{ padding: '56px 0 96px', maxWidth: 820 }}>
          <article style={{ fontSize: 16.5, lineHeight: 1.72, color: 'var(--text2)' }}>
            {children}
          </article>
        </section>
      </main>

      {/* Footer */}
      <footer style={{ background: 'var(--bg)', borderTop: '1px solid var(--hairline)', padding: '40px 0 56px' }}>
        <div className="wrap">
          <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 24, flexWrap: 'wrap' }}>
            <Link href="/" className="inline-flex items-center gap-2.5 serif" style={{ fontSize: 20, fontWeight: 600, letterSpacing: '-0.02em' }}>
              <span style={{ width: 28, height: 28, borderRadius: 9, overflow: 'hidden', boxShadow: '0 2px 10px rgba(185,107,51,0.4)', flexShrink: 0, display: 'block' }}>
                <Image unoptimized src="/argo-logo.png" width={28} height={28} alt="" />
              </span>
              Argo
            </Link>
            <div style={{ display: 'flex', gap: 24, flexWrap: 'wrap', alignItems: 'center', fontSize: 14 }}>
              <Link href="/privacy" style={{ color: 'var(--text2)' }}>Privacy Policy</Link>
              <Link href="/terms" style={{ color: 'var(--text2)' }}>Terms</Link>
              <a href="mailto:konradmgnat@gmail.com" style={{ color: 'var(--text2)' }}>Support</a>
            </div>
          </div>
          <SocialLinks marginTop={28} />
          <p style={{ marginTop: 24, fontSize: 13, color: 'var(--text3)' }}>
            © 2026 Argo · Built by{' '}
            <a href="https://x.com/konrad_gnat" target="_blank" rel="noopener noreferrer" style={{ color: 'var(--accentDeep)', fontWeight: 600 }}>Konrad Gnat</a>
          </p>
        </div>
      </footer>
    </>
  )
}

/* ── Typographic primitives ── */
function H2({ children }: { children: React.ReactNode }) {
  return (
    <h2 className="serif" style={{ fontSize: 25, fontWeight: 600, letterSpacing: '-0.02em', color: 'var(--text)', marginTop: 44, marginBottom: 14, lineHeight: 1.2 }}>
      {children}
    </h2>
  )
}
function H3({ children }: { children: React.ReactNode }) {
  return (
    <h3 style={{ fontSize: 17, fontWeight: 700, color: 'var(--text)', marginTop: 26, marginBottom: 8 }}>
      {children}
    </h3>
  )
}
function P({ children, style }: { children: React.ReactNode; style?: React.CSSProperties }) {
  return <p style={{ marginBottom: 16, ...style }}>{children}</p>
}
function UL({ items }: { items: React.ReactNode[] }) {
  return (
    <ul style={{ margin: '0 0 16px', paddingLeft: 0, display: 'flex', flexDirection: 'column', gap: 10 }}>
      {items.map((it, i) => (
        <li key={i} style={{ display: 'flex', gap: 12, alignItems: 'flex-start' }}>
          <span style={{ color: 'var(--accent)', flexShrink: 0, marginTop: 9, width: 6, height: 6, borderRadius: '50%', background: 'var(--accent)' }} />
          <span>{it}</span>
        </li>
      ))}
    </ul>
  )
}

/* ──────────────────────────────────────────────────────────────────────────
 * PRIVACY POLICY
 * ────────────────────────────────────────────────────────────────────────── */
export function PrivacyContent() {
  return (
    <>
      <P>
        This Privacy Policy explains how Argo (&ldquo;Argo,&rdquo; &ldquo;we,&rdquo; &ldquo;us,&rdquo; or
        &ldquo;our&rdquo;) collects, uses, and protects your information when you use the
        Argo mobile application and related services (the &ldquo;Service&rdquo;). Argo is a
        private, AI-assisted journaling app. Your journal is among the most personal data a
        person can keep, and protecting it is central to how the Service is designed.
      </P>
      <P>
        By using the Service, you agree to this Privacy Policy and to the
        <Link href="/terms" style={{ color: 'var(--accentDeep)', fontWeight: 600 }}> Terms of Service</Link>,
        which are also included at the end of this page.
      </P>

      <H2>1. Information we collect</H2>
      <H3>Account information</H3>
      <P>
        When you create an account, we collect the information provided by your chosen sign-in
        method (for example, Sign in with Apple or Google), which may include a name, email
        address, or a privacy-relay address. We use this only to authenticate you and operate
        your account.
      </P>
      <H3>Journal content</H3>
      <P>
        The Service lets you capture entries as text, voice recordings, video, and photographs
        (including photos of handwritten pages). This content, along with derived data such as
        transcripts, summaries, insights, tags, and emotional analysis, is stored so the Service
        can function and so the AI can draw on your history.
      </P>
      <H3>Usage and device information</H3>
      <P>
        We collect limited technical information needed to run and improve the Service, such as
        app version, device type, basic diagnostics, crash logs, and feature-usage signals (for
        example, daily word totals). We do not use this to build advertising
        profiles.
      </P>
      <H3>Payment information</H3>
      <P>
        Subscriptions are processed by Apple through the App Store.
        We do not collect or store your payment-card details; we receive only the transaction
        and entitlement status needed to unlock features you have purchased.
      </P>

      <H2>2. How we use your information</H2>
      <UL items={[
        'To provide the core Service, storing your entries and generating transcripts, summaries, insights, prompts, daily insight cards, and conversational replies.',
        'To maintain features such as your daily 750-word goal, and statistics.',
        'To authenticate you, operate your account, and provide customer support.',
        'To keep the Service secure, prevent abuse, and diagnose technical problems.',
        'To comply with legal obligations.',
      ]} />

      <H2>3. Transcription and on-device processing</H2>
      <P>
        When you dictate into a text field, speech-to-text runs on your device using Apple&apos;s
        on-device framework, and that audio is not required to leave your device. Standard photo
        entries use on-device optical character recognition (OCR).
      </P>
      <P>
        When you choose Hand to transcribe a handwritten page, the selected image is sent over an
        encrypted connection through Argo&apos;s API to Venice AI&apos;s Gemini 3.5 Flash model.
        Venice receives the image and transcription instructions. The resulting text and image are
        encrypted in your saved journal entry. The entry also records the model and prompt version
        used for transcription.
      </P>
      <P>
        Voice and video journal entries are handled differently: to produce an accurate transcript,
        the recording&apos;s audio is sent over an encrypted connection to our speech-to-text
        provider (Deepgram, see Section 6), transcribed to text, and not retained by that provider
        for other purposes.
      </P>

      <H2>4. Encryption</H2>
      <P>
        Your entries and associated media are encrypted in transit and at rest. Sensitive text
        fields are protected with a per-user encryption envelope so that journal content is not
        stored in plaintext.
      </P>

      <H2>5. AI processing</H2>
      <P>
        If you confirm an image in a companion chat, Argo processes your prompt and the
        references shown in the preview through Venice AI. This tool uses models listed as
        Private by Venice, with zero retention of input and output content after processing.
        Argo removes image metadata and saves the generated image in your encrypted vault.
        Billing records include the model, image count and cost. They exclude prompts and images.
      </P>
      <P>
        Some features (AI insights, pattern analysis, daily insight cards, emotional analysis,
        and chat or live-voice conversations) are produced using the third-party AI providers
        named in Section 6. To generate them, the content a feature needs is sent to those
        providers over an encrypted connection so they can process it on our behalf.
      </P>
      <P>
        What is shared is largely up to you. It includes your journal text and, for voice
        features, your audio, together with the details you chose to provide during onboarding:
        the name you enter, the biography you write about yourself, and other profile information
        you add (for example your age, location, work, and interests). You decide how much of this
        to share. You provide only what you feel comfortable sharing, and you can leave any
        onboarding field blank. We send a feature only the data it needs, and our providers may
        use it solely to provide these features to you.
      </P>
      <P style={{ fontWeight: 600, color: 'var(--text)' }}>
        Your journal is never used to train AI models, not ours, and not those of our providers.
      </P>

      <H3>Persona video</H3>
      <p>
        Standard animates the portrait on your device. Optional Premium video sends the
        persona portrait and the assistant&apos;s spoken replies to a remote video renderer
        after you confirm the price. Replies may include private details from your journal.
        The renderer does not need your camera, microphone recording or journal history.
        Rendering credits are separate from AI and speech usage.
      </p>
      <H3>Live voice calls</H3>
      <P>
        For storage and text features, our servers cannot read your journal: entries are kept
        encrypted and are only ever decrypted on your device. Live voice calls follow the same
        rule: your encryption key stays on your device and is not sent to our servers. So that
        the AI can recall relevant memories from your past entries as you speak, your device
        decrypts the entries needed for a reply and sends that text, together with your
        conversation, over an encrypted connection through our server to the AI provider that
        generates the reply. Speech recognition and speech playback run on your device once its
        speech models have loaded. While they are loading, a call may use our server for them
        instead, in which case the audio of what you say, or the text of the reply, is sent over
        an encrypted connection to produce the transcript or the spoken reply.
      </P>
      <P>
        For live voice calls specifically, the model that reasons over those memories currently
        runs on Venice AI (see Section 6), a provider whose privacy tier for this use is
        anonymized and encrypted in transit, <strong>not</strong>{' '}
        inside a hardware secure enclave, because no enclave model is yet fast enough for real-time
        speech. Moving live voice to enclave-based inference is on our roadmap. Every other AI
        feature (chat, insights, summaries, and daily prompts) is processed by one of two
        providers depending on which is active for that feature: either inside a hardware secure
        enclave (Morpheus), or, currently the default, through Venice AI's anonymized,
        encrypted-in-transit pipeline running DeepSeek V4.1 Flash Uncensored. If you pick a
        different model in the app's AI settings, the features you use send their content to that model instead.
      </P>

      <H2>Advertising and analytics: the website and the app are different</H2>
      <P>
        <strong>This website</strong> measures its own advertising. If you accept when
        asked, we load measurement cookies from Meta and Google so we can tell which ad
        brought you here and whether the page worked. Decline and neither one loads.
      </P>
      <P>
        <strong>The Argo app</strong> is a different matter. It contains no advertising
        SDKs and no third-party trackers, it never shows you an App Tracking Transparency
        prompt because it has nothing to ask you for, and it does not track you across
        other apps or websites. The app measures how its own features are used, and it
        sends those measurements to our own servers, which pass them on to our analytics
        provider. The provider never sees your device address, and your journal content is
        never part of it: no titles, no entry text, no transcripts, not even how long
        anything you wrote was.
      </P>
      <P>
        We cannot connect a visit to this website to an install of the app, and we have not
        tried to. What we can see is that a given ad campaign led to some number of App
        Store visits, and separately that some number of installs happened. Those stay two
        different numbers.
      </P>

      <P>
        To rank personas, Argo counts conversations and words exchanged in saved hosted chats and calls.
        We store the persona ID, a one-way identifier for the conversation and a word count.
        These statistics exclude message text, greetings and temporary conversations.
        Directory searches, filters and the IDs used to show favorites are processed to return matching profiles.
      </P>

      <H2>6. Third-party service providers</H2>
      <P>
        We share only what is necessary with a limited set of processors who help us run the
        Service, each acting under contractual confidentiality and security obligations. Each of
        these providers is contractually bound to protect your data to the same or an equivalent
        standard as described in this policy, and to process it only to provide these features,
        never to train their models and never for advertising. These currently include, by
        category:
      </P>
      <UL items={[
        'Cloud hosting and database / authentication providers (for example, Google Firebase / Firestore) to store accounts and encrypted data.',
        'In hosted persona chats and calls, a question about public information can automatically send keywords from your current message to Brave Search through Venice AI. Explicit searches send the query you provide. Argo does not add your journal, profile, saved memories or conversation history to the search query.',
        'AI model providers (for example, Morpheus or Venice AI) to generate insights, summaries, prompts, and conversation, and to run the conversational model during live voice calls.',
        'Speech-to-text providers (for example, Deepgram) to transcribe your voice and video journal entries into text.',
        'AI inference processors for chat, insights, summaries, and daily prompts: depending on which is active for a given feature, our models run either inside a hardware secure enclave (Morpheus, a trusted execution environment) or, currently the default, through Venice AI\'s anonymized, encrypted-in-transit pipeline. Live voice calls currently default to Venice AI, since no enclave model is yet fast enough for real-time speech, so the journal context your device sends during a call (see Section 5) goes to that provider rather than to an enclave. Moving live voice into the enclave is on our roadmap.',
        'Subscription-management providers (for example, RevenueCat) to process purchases and manage your subscription and entitlement status.',
        'An image provider (for example, Unsplash) used to match a themed photograph to your daily insight card; photographer attribution is shown on the card.',
        'Apple, for sign-in, subscriptions, and in-app purchases.',
        'Product analytics (PostHog), which receives feature-usage events (for example, that an entry was created and whether it was text or voice) routed through our own servers rather than directly from your device. It never receives journal content, and it never receives your device address.',
        'Website-only advertising measurement (Meta and Google), used on our marketing website to measure ad campaigns, and only after you accept when asked. These are not present in the Argo app.',
      ]} />
      <P>
        We do not sell your personal information, and we do not share your journal content with
        third parties for their own marketing.
      </P>

      <H2>7. Sharing you control</H2>
      <P>
        The Service lets you generate a shareable Daily Insights card. Sharing is always
        initiated by you. Any entry you mark as excluded from sharing is left out of the card and
        of the insights it summarizes. When you choose to share a card through your device&apos;s
        share sheet, the receiving app or service handles that content under its own terms.
      </P>

      <H2>8. Data retention &amp; deletion</H2>
      <P>
        We retain your information for as long as your account is active. You can delete
        individual entries at any time. You can also delete your account, which permanently
        removes your entries, derived AI data, and media. Some limited records may be retained
        where required to comply with legal, tax, or security obligations.
      </P>

      <H2>9. Your rights</H2>
      <P>
        Depending on where you live, you may have rights to access, correct, export, or delete
        your personal information, and to object to or restrict certain processing. You can
        exercise many of these rights directly in the app, or by contacting us at the address
        below.
      </P>

      <H2>10. Children</H2>
      <P>
        The Service is not directed to children. You must meet the minimum age required by your
        jurisdiction and the App Store to use it, and in any case be at least 13 years old (or
        older where local law requires). We do not knowingly collect personal information from
        children below the applicable age.
      </P>

      <H2>11. Security</H2>
      <P>
        We use technical and organizational measures, including encryption and access controls,
        to protect your information. No method of transmission or storage
        is completely secure, but we work to protect your data and to limit who can access it.
      </P>

      <H2>12. International transfers</H2>
      <P>
        Your information may be processed in countries other than your own. Where required, we
        rely on appropriate safeguards for such transfers.
      </P>

      <H2>13. Open source</H2>
      <P>
        The Argo iOS app and backend are publicly available on GitHub. Our privacy practices
        are not only a promise: much of the implementation can be read and verified in the code.
      </P>

      <H2>14. Changes to this policy</H2>
      <P>
        We may update this Privacy Policy from time to time. When we make material changes, we
        will update the &ldquo;Last updated&rdquo; date above and, where appropriate, notify you in the app.
      </P>

      <H2>15. Contact us</H2>
      <P>
        Questions about this policy or your data? Email us at{' '}
        <a href="mailto:konradmgnat@gmail.com" style={{ color: 'var(--accentDeep)', fontWeight: 600 }}>konradmgnat@gmail.com</a>.
      </P>

      {/* Terms of Service included on the Privacy page, per request */}
      <div style={{ marginTop: 64, paddingTop: 8, borderTop: '1px solid var(--hairline2)' }}>
        <TermsContent heading="Terms of Service" />
      </div>
    </>
  )
}

/* ──────────────────────────────────────────────────────────────────────────
 * TERMS OF SERVICE (generic)
 * ────────────────────────────────────────────────────────────────────────── */
export function TermsContent({ heading }: { heading?: string }) {
  return (
    <>
      {heading && (
        <h2 className="serif" style={{ fontSize: 30, fontWeight: 600, letterSpacing: '-0.025em', color: 'var(--text)', marginTop: 32, marginBottom: 18, lineHeight: 1.15 }}>
          {heading}
        </h2>
      )}

      <P>
        These Terms of Service (&ldquo;Terms&rdquo;) govern your use of the Argo application and
        related services (the &ldquo;Service&rdquo;). By creating an account or using the Service, you
        agree to these Terms. If you do not agree, do not use the Service.
      </P>

      <H2>1. The Service</H2>
      <P>
        Argo is a private, AI-assisted journaling app. It lets you capture entries in text,
        voice, video, and photos, and provides AI-generated transcripts, summaries, insights,
        prompts, daily insight cards, and text or live-voice conversation with an AI
        grounded in your own entries. Features may change, improve, or be discontinued over time.
      </P>

      <H2>2. Eligibility</H2>
      <P>
        You must be at least 13 years old (or older if required by your jurisdiction or the App
        Store) and able to form a binding contract to use the Service.
      </P>

      <H2>3. Your account</H2>
      <P>
        You access the Service by signing in through a supported provider. You are responsible
        for activity under your account and for keeping your sign-in method secure. Notify us
        promptly of any unauthorized use.
      </P>

      <H2>4. Subscriptions and billing</H2>
      <UL items={[
        'The Service is offered as a monthly or annual subscription. Subscriptions are sold and managed through the Apple App Store and are billed to your Apple account.',
        'Subscriptions renew automatically unless cancelled at least 24 hours before the end of the current period. Manage or cancel your subscription in your App Store account settings.',
        'Paid plans are Argo Pro and Argo Max. Each includes a monthly allowance of AI credits (600 for Argo Pro, 2,200 for Argo Max). Every Argo-funded AI action uses credits, including automatic processing of your entries. The allowance resets at the start of each billing month, unused monthly credits do not carry over, have no cash value and cannot be transferred. Purchased packs never expire. Manual requests use them after monthly credits run out. When both are empty, hosted AI pauses; your journal stays available.',
        'Prices may change; we will give notice as required. Refunds, where applicable, are handled according to Apple’s policies.',
      ]} />

      <H2>5. Your content &amp; ownership</H2>
      <P>
        You own your journal entries and the content you create. You grant us only the limited
        license needed to host, process, encrypt, transcribe, analyze, and display your content
        in order to provide the Service to you. We do not claim ownership of your content and we
        do not use it to train AI models.
      </P>

      <H2>6. Acceptable use</H2>
      <P>You agree not to:</P>
      <UL items={[
        'Use the Service for any unlawful purpose or to upload content you do not have the right to use.',
        'Attempt to access other users’ data, breach security, or disrupt the Service.',
        'Reverse engineer or misuse the Service except as permitted by its open-source license.',
        'Use the Service to harm yourself or others, or in place of emergency or professional help.',
      ]} />

      <H2>7. AI features &amp; no professional advice</H2>
      <P>
        AI-generated insights, prompts, summaries, emotional analysis, and conversation are for
        personal reflection only. They may be inaccurate or incomplete and are not professional,
        medical, psychological, legal, or financial advice, diagnosis, or treatment. The Service
        is not a crisis or mental-health service. If you are in distress or in an emergency,
        contact a qualified professional or your local emergency services.
      </P>

      <H2>8. Privacy</H2>
      <P>
        Your use of the Service is also governed by our{' '}
        <Link href="/privacy" style={{ color: 'var(--accentDeep)', fontWeight: 600 }}>Privacy Policy</Link>,
        which describes how we collect, use, and protect your information.
      </P>

      <H2>9. Intellectual property &amp; open source</H2>
      <P>
        The Argo name and brand are our property. The application and backend source code
        are made available on GitHub under their applicable open-source license; your use of that
        code is governed by that license.
      </P>

      <H2>10. Third-party services</H2>
      <P>
        The Service relies on third-party providers (such as hosting, authentication, AI, and the
        App Store). We are not responsible for third-party services, and your use of them may be
        subject to their own terms.
      </P>

      <H2>11. Disclaimers</H2>
      <P>
        The Service is provided &ldquo;as is&rdquo; and &ldquo;as available,&rdquo; without warranties of any kind,
        whether express or implied, including fitness for a particular purpose and
        non-infringement, to the fullest extent permitted by law. We do not warrant that the
        Service will be uninterrupted, error-free, or that AI output will be accurate.
      </P>

      <H2>12. Limitation of liability</H2>
      <P>
        To the maximum extent permitted by law, Argo and its operators will not be liable for
        any indirect, incidental, special, consequential, or punitive damages, or for any loss of
        data, profits, or goodwill. Our total liability for any claim relating to the Service will
        not exceed the amount you paid for the Service in the twelve months before the claim.
      </P>

      <H2>13. Indemnification</H2>
      <P>
        You agree to indemnify and hold harmless Argo and its operators from claims arising
        out of your misuse of the Service or violation of these Terms.
      </P>

      <H2>14. Termination</H2>
      <P>
        You may stop using the Service and delete your account at any time. We may suspend or
        terminate access if you violate these Terms or to protect the Service. Provisions that by
        their nature should survive termination will survive.
      </P>

      <H2>15. Changes to these Terms</H2>
      <P>
        We may update these Terms from time to time. Material changes will be reflected by an
        updated date and, where appropriate, in-app notice. Continued use after changes take
        effect constitutes acceptance.
      </P>

      <H2>16. Governing law</H2>
      <P>
        These Terms are governed by the laws of the operator&apos;s principal place of business,
        without regard to conflict-of-laws rules, except where mandatory local consumer-protection
        laws apply to you.
      </P>

      <H2>17. Contact</H2>
      <P>
        Questions about these Terms? Email{' '}
        <a href="mailto:konradmgnat@gmail.com" style={{ color: 'var(--accentDeep)', fontWeight: 600 }}>konradmgnat@gmail.com</a>.
      </P>
    </>
  )
}
