'use client'

// Journal Detail (design B.9), read one entry + its AI. M2 builds the
// TEXT-relevant behavior in full (body, AI Summary/Insights/Prompts once the
// server produces them, exclude-from-share); Related and Chat are later
// milestones (placeholders below).
//
// Live-decodes the doc via a single-doc `onSnapshot` (so an async summary/
// insights/prompts write from the server appears without a refresh) rather
// than a one-shot `getEntry`. The DEK is guaranteed present here: `KeyUnlockGate`
// resolves the key before any authenticated route renders, so this page never
// mounts without one. That is why there is no key-arrival race to handle.

import { useCallback, useEffect, useMemo, useRef, useState, use } from 'react'
import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { doc, onSnapshot } from 'firebase/firestore'
import { ArrowRight, AudioLines, ChevronDown, Ellipsis, Loader2, MessageCircle, Pencil, RefreshCw, Trash2 } from 'lucide-react'
import { auth, db } from '@/lib/firebase'
import { getCachedDEK } from '@/lib/crypto/dek'
import { fetchDecryptedObjectUrl, fetchViewUrls } from '@/lib/api/media'
import { decodeEntry } from '@/lib/firestore/codec'
import { createChat } from '@/lib/firestore/chats'
import { deleteEntry, setExcludeFromShare } from '@/lib/firestore/journals'
import { fetchRelated, fetchSummary, type RelatedEntry } from '@/lib/api/ai'
import { aiRefusal, isAIRefused, type AIRefusal } from '@/lib/credits/refusal'
import { BACKGROUND, type RequestTags } from '@/lib/credits/headers'
import AIRefusalNotice from '@/components/app/AIRefusalNotice'
import EntryEditModal from '@/components/app/EntryEditModal'
import TypePill from '@/components/app/TypePill'
import HandTranscript from '@/components/app/HandTranscript'
import { Skeleton, SkeletonRow } from '@/components/app/Skeleton'
import EmptyState from '@/components/app/EmptyState'
import { CognitiveMapPanel } from '@/components/app/CognitiveMapPanel'
import ProGate from '@/components/app/ProGate'
import { formatEntryDateTime, truncatePreview } from '@/components/app/entryFormat'
import type { JournalEntry } from '@/lib/firestore/models'

type DetailStatus = 'loading' | 'ready' | 'notFound' | 'decryptFailed'
type DetailTab = 'main' | 'map' | 'insights' | 'prompts' | 'related'

// Map sits second, right after Main, because it is the second thing you do with an
// entry. Matches the iOS `JournalDetailTab` ordering.
const TABS: { key: DetailTab; label: string }[] = [
  { key: 'main', label: 'Main' },
  { key: 'map', label: 'Map' },
  { key: 'insights', label: 'Insights' },
  { key: 'prompts', label: 'Prompts' },
  { key: 'related', label: 'Related' },
]

/** On-demand/regenerate summary fetch state, keyed by entry id so switching
 * tabs (which unmounts/remounts `MainTab`) doesn't lose progress or re-fetch. */
type SummaryFetchState =
  | { status: 'loading' }
  | { status: 'loaded'; text: string }
  | { status: 'error' }
  // The server declined a summary the person asked for (HTTP 402).
  | { status: 'refused'; refusal: AIRefusal }

/** Live-Related fetch state, keyed by entry id (design §3 M3-T2: "cache the
 * result in component state keyed by entry id so switching tabs doesn't
 * refetch"). */
type RelatedFetchState = { status: 'loading' } | { status: 'loaded'; items: RelatedEntry[] } | { status: 'error' }

/** Stale iff the entry was content-edited after its stored summary (or a
 * content edit exists but no summary has ever been generated), mirrors iOS
 * "Regenerate only when stale" (design §3 M3-T2). */
function isSummaryStale(entry: Pick<JournalEntry, 'contentEditedAt' | 'summary'>): boolean {
  if (!entry.contentEditedAt) return false
  const generatedAt = entry.summary?.generatedAt
  if (!generatedAt) return true
  return entry.contentEditedAt.getTime() > generatedAt.getTime()
}

export default function JournalDetailPage({ params }: { params: Promise<{ id: string }> }) {
  const { id } = use(params)
  const [entry, setEntry] = useState<JournalEntry | null>(null)
  const [status, setStatus] = useState<DetailStatus>('loading')
  const [tab, setTab] = useState<DetailTab>('main')

  useEffect(() => {
    let cancelled = false
    setStatus('loading')
    setEntry(null)
    setTab('main')

    const decodeLatest = async (raw: Record<string, unknown>, dek: CryptoKey) => {
      if (cancelled) return
      try {
        const decoded = await decodeEntry(id, raw, dek)
        if (cancelled) return
        if (decoded === null) setStatus('decryptFailed')
        else if (decoded.userId !== auth.currentUser?.uid) {
          // Cheap defense-in-depth: this doc decrypted fine (so it's a
          // legitimate envelope for someone's DEK) but doesn't belong to the
          // signed-in user. Security rules + fail-closed decoding already
          // protect against cross-tenant reads, this is just an explicit
          // client-side assertion, treated the same as decrypt-fail/not-found.
          console.error('[journal-detail] owner mismatch: entry.userId does not match current user')
          setStatus('decryptFailed')
        } else {
          setEntry(decoded)
          setStatus('ready')
        }
      } catch (err) {
        if (!cancelled) {
          console.error('[journal-detail] decode failed:', err)
          setStatus('decryptFailed')
        }
      }
    }

    const unsubscribe = onSnapshot(
      doc(db, 'journals', id),
      (snap) => {
        if (cancelled) return
        if (!snap.exists()) {
          setStatus('notFound')
          return
        }
        const dek = getCachedDEK()
        if (!dek) {
          // Unreachable behind KeyUnlockGate. Fail closed rather than render
          // ciphertext or an empty entry that would read as data loss.
          console.error('[journal-detail] no encryption key loaded')
          setStatus('decryptFailed')
          return
        }
        void decodeLatest(snap.data(), dek)
      },
      (err) => {
        if (!cancelled) {
          console.error('[journal-detail] snapshot error:', err)
          setStatus('decryptFailed')
        }
      },
    )

    return () => {
      cancelled = true
      unsubscribe()
    }
  }, [id])

  if (status === 'notFound') {
    return <EmptyState title="Entry not found" message="This entry may have been deleted." />
  }
  if (status === 'decryptFailed') {
    return (
      <EmptyState
        title="This entry couldn't be opened."
        message="We weren't able to decrypt it on this device."
      />
    )
  }
  if (status === 'loading' || !entry) {
    return <DetailSkeleton />
  }

  return <DetailLoaded entry={entry} tab={tab} onTabChange={setTab} />
}

function DetailLoaded({
  entry,
  tab,
  onTabChange,
}: {
  entry: JournalEntry
  tab: DetailTab
  onTabChange: (tab: DetailTab) => void
}) {
  const router = useRouter()
  const [optionsOpen, setOptionsOpen] = useState(false)
  const [editing, setEditing] = useState(false)
  const [confirmingDelete, setConfirmingDelete] = useState(false)
  const [deleting, setDeleting] = useState(false)
  const [deleteError, setDeleteError] = useState<string | null>(null)
  const [chatPickerOpen, setChatPickerOpen] = useState(false)
  const [creatingChat, setCreatingChat] = useState(false)
  const [excludeOverride, setExcludeOverride] = useState<boolean | null>(null)
  const exclude = excludeOverride ?? entry.excludeFromShare

  // Chat picker (design B.9e): "Start Text Chat" creates a journal-linked
  // chat and pushes straight into the conversation; "Start Voice Call" is
  // M6 and stays disabled here.
  const handleStartTextChat = useCallback(async () => {
    if (creatingChat) return
    setChatPickerOpen(false)
    setCreatingChat(true)
    try {
      const id = await createChat({ kind: 'text', journalId: entry.id, journalTitle: entry.title })
      router.push(`/chats/${id}`)
    } catch (err) {
      console.error('[journal-detail] createChat failed:', err)
      setCreatingChat(false)
    }
  }, [creatingChat, entry.id, entry.title, router])

  // Reset the optimistic override whenever we land on a fresh decode of a
  // (possibly different) entry so a stale override can't shadow real data.
  const entryId = entry.id
  useEffect(() => {
    setExcludeOverride(null)
  }, [entryId])

  // Also clear the override as soon as an incoming snapshot confirms it (the
  // value changed via this override OR elsewhere, e.g. another device), an
  // override that only ever resets on entry-id change would otherwise shadow
  // a real, server-confirmed value indefinitely once set.
  const entryExcludeFromShare = entry.excludeFromShare
  useEffect(() => {
    if (excludeOverride !== null && entryExcludeFromShare === excludeOverride) {
      setExcludeOverride(null)
    }
  }, [entryExcludeFromShare, excludeOverride])

  const handleToggleExclude = async () => {
    const next = !exclude
    setExcludeOverride(next)
    try {
      await setExcludeFromShare(entry.id, next)
    } catch (err) {
      console.error('[journal-detail] setExcludeFromShare failed:', err)
      setExcludeOverride(!next)
    }
  }

  // Delete the entry, then leave the (now-gone) detail page. RAG/S3 cleanup is
  // a later milestone, `deleteEntry` only removes the Firestore doc (design
  // §6, matches iOS web-scope). We navigate away on success; the list's live
  // stream drops the row on its own.
  const handleDelete = async () => {
    if (deleting) return
    setDeleting(true)
    setDeleteError(null)
    try {
      await deleteEntry(entry.id)
      router.replace('/journal')
    } catch (err) {
      console.error('[journal-detail] deleteEntry failed:', err)
      setDeleteError('We couldn’t delete this entry. Please try again.')
      setDeleting(false)
    }
  }

  // On-demand summary (lazy fetch + Regenerate) and live-Related state are
  // both lifted up here, `MainTab`/`RelatedTab` unmount whenever `tab`
  // switches away from them (see the `{tab === 'x' && <XTab/>}` render below),
  // so any local `useState` inside those components would be lost on every
  // tab switch. Keying by entry id (rather than resetting wholesale) means
  // the fetch-once guard and the Related cache both naturally survive a
  // switch back to an entry visited earlier in the same page lifetime too.
  const [summaryFetches, setSummaryFetches] = useState<Record<string, SummaryFetchState>>({})
  const fetchedSummaryOnceRef = useRef<Set<string>>(new Set())
  const [relatedFetches, setRelatedFetches] = useState<Record<string, RelatedFetchState>>({})
  const fetchedRelatedOnceRef = useRef<Set<string>>(new Set())

  // Fires an on-demand `fetchSummary` and records the guard, whether it's the
  // very first lazy fetch, a Retry-after-error, or an explicit Regenerate,
  // all three are the same operation: get a fresh plaintext summary and show
  // it (never persisted; the server owns `entry.summary`).
  //
  // `tags` says who started it. The lazy fetch on opening an entry passes
  // BACKGROUND; Retry and Regenerate are user actions and pass nothing.
  const runSummaryFetch = useCallback((id: string, tags?: RequestTags) => {
    fetchedSummaryOnceRef.current.add(id)
    setSummaryFetches((prev) => ({ ...prev, [id]: { status: 'loading' } }))
    fetchSummary(id, tags)
      .then((res) => setSummaryFetches((prev) => ({ ...prev, [id]: { status: 'loaded', text: res.text } })))
      .catch((err) => {
        const refusal = aiRefusal(err)
        if (refusal) {
          setSummaryFetches((prev) => ({ ...prev, [id]: { status: 'refused', refusal } }))
          return
        }
        if (isAIRefused(err)) {
          // A declined automatic summary stops quietly: drop the loading state
          // and show nothing, as if no summary had been attempted.
          setSummaryFetches((prev) => {
            const next = { ...prev }
            delete next[id]
            return next
          })
          return
        }
        console.error('[journal-detail] fetchSummary failed:', err)
        setSummaryFetches((prev) => ({ ...prev, [id]: { status: 'error' } }))
      })
  }, [])

  const storedSummaryText = entry.summary?.text
  const vectorIndexed = entry.vector.status === 'indexed'
  useEffect(() => {
    // Only auto-fetch while the Main tab is actually visible, there's no
    // stored summary yet (the server hasn't written one for this decode), the
    // entry has finished RAG indexing (`vector.status === 'indexed'`, while
    // still pending, the stored summary will arrive later via the live
    // subscription, so we keep showing "Analyzing…" instead of racing the
    // indexer), and we haven't already fetched once for this entry id.
    if (tab !== 'main') return
    if (storedSummaryText) return
    if (!vectorIndexed) return
    if (fetchedSummaryOnceRef.current.has(entryId)) return
    runSummaryFetch(entryId, BACKGROUND)
  }, [tab, entryId, storedSummaryText, vectorIndexed, runSummaryFetch])

  const runRelatedFetch = useCallback((id: string) => {
    fetchedRelatedOnceRef.current.add(id)
    setRelatedFetches((prev) => ({ ...prev, [id]: { status: 'loading' } }))
    fetchRelated(id)
      .then((res) => setRelatedFetches((prev) => ({ ...prev, [id]: { status: 'loaded', items: res.related } })))
      .catch((err) => {
        console.error('[journal-detail] fetchRelated failed:', err)
        setRelatedFetches((prev) => ({ ...prev, [id]: { status: 'error' } }))
      })
  }, [])

  useEffect(() => {
    if (tab !== 'related') return
    if (fetchedRelatedOnceRef.current.has(entryId)) return
    runRelatedFetch(entryId)
  }, [tab, entryId, runRelatedFetch])

  const analyzing = entry.vector.status !== 'indexed'
  const createdLabel = useMemo(
    () =>
      new Intl.DateTimeFormat(undefined, {
        month: 'short',
        day: 'numeric',
        year: 'numeric',
        hour: 'numeric',
        minute: '2-digit',
      }).format(entry.createdAt),
    [entry.createdAt],
  )

  return (
    <div className="flex flex-col gap-5">
      <header className="flex flex-col gap-2">
        <div className="flex items-start justify-between gap-3">
          <h1 className="serif text-[26px] font-semibold leading-tight" style={{ color: 'var(--text)' }}>
            {entry.title || 'Untitled'}
          </h1>
          <div className="relative shrink-0">
            <button
              type="button"
              onClick={() => setChatPickerOpen((o) => !o)}
              disabled={creatingChat}
              aria-haspopup="menu"
              aria-expanded={chatPickerOpen}
              className="flex items-center gap-0.5 rounded-full px-3 py-1.5 font-sans text-sm font-medium transition-opacity hover:opacity-70 disabled:cursor-not-allowed disabled:opacity-50"
              style={{ color: 'var(--accentDeep)', border: '1px solid var(--hairline)' }}
            >
              {creatingChat ? (
                <Loader2 size={14} strokeWidth={2.25} className="animate-spin" />
              ) : (
                <>
                  Chat <ArrowRight size={14} strokeWidth={2} />
                </>
              )}
            </button>
            {chatPickerOpen && (
              <div
                role="menu"
                aria-label="Start a chat"
                className="absolute right-0 top-9 z-10 w-56 rounded-2xl p-2"
                style={{ background: 'var(--surface)', border: '1px solid var(--hairline)', boxShadow: 'var(--shadowHover)' }}
              >
                <p
                  className="px-3 pb-1.5 pt-1 font-sans text-xs font-semibold"
                  style={{ color: 'var(--text3)' }}
                >
                  Context: {entry.title || 'Untitled'}
                </p>
                <button
                  type="button"
                  role="menuitem"
                  onClick={() => void handleStartTextChat()}
                  className="flex w-full items-center gap-2.5 rounded-xl px-3 py-2.5 text-left font-sans text-sm font-medium transition-colors hover:opacity-80"
                  style={{ color: 'var(--text)' }}
                >
                  <MessageCircle size={16} strokeWidth={1.75} style={{ color: 'var(--accent)' }} />
                  Start Text Chat
                </button>
                <button
                  type="button"
                  role="menuitem"
                  disabled
                  title="Voice chat, coming soon"
                  className="flex w-full cursor-not-allowed items-center gap-2.5 rounded-xl px-3 py-2.5 text-left font-sans text-sm font-medium opacity-40"
                  style={{ color: 'var(--text2)' }}
                >
                  <AudioLines size={16} strokeWidth={1.75} />
                  Start Voice Call
                </button>
              </div>
            )}
          </div>
        </div>
        <p className="font-sans text-sm" style={{ color: 'var(--text2)' }}>
          created {createdLabel} · {entry.wordCount} {entry.wordCount === 1 ? 'word' : 'words'}
        </p>

        <div className="flex items-center justify-between">
          <TypePill type={entry.type} />
          <div className="relative">
            <button
              type="button"
              onClick={() =>
                setOptionsOpen((o) => {
                  if (o) {
                    // Closing, reset any in-progress delete confirmation.
                    setConfirmingDelete(false)
                    setDeleteError(null)
                  }
                  return !o
                })
              }
              aria-label="Entry options"
              className="flex h-8 w-8 items-center justify-center rounded-full transition-opacity hover:opacity-70"
              style={{ color: 'var(--text2)' }}
            >
              <Ellipsis size={20} strokeWidth={1.75} />
            </button>
            {optionsOpen && (
              <div
                className="absolute right-0 top-9 z-10 w-56 rounded-2xl p-4"
                style={{ background: 'var(--surface)', border: '1px solid var(--hairline)', boxShadow: 'var(--shadowHover)' }}
              >
                <p className="font-sans text-xs font-semibold uppercase tracking-wide" style={{ color: 'var(--text3)' }}>
                  Details
                </p>
                <dl className="mt-2 flex flex-col gap-1.5 font-sans text-[13px]" style={{ color: 'var(--text2)' }}>
                  <div className="flex justify-between gap-3">
                    <dt>Created</dt>
                    <dd style={{ color: 'var(--text)' }}>{createdLabel}</dd>
                  </div>
                  <div className="flex justify-between gap-3">
                    <dt>Words</dt>
                    <dd style={{ color: 'var(--text)' }}>{entry.wordCount}</dd>
                  </div>
                  {entry.handwritingTranscription && <>
                    <div className="flex justify-between gap-3">
                      <dt>Transcribed with</dt>
                      <dd className="text-right break-all" style={{ color: 'var(--text)' }}>{entry.handwritingTranscription.modelId}</dd>
                    </div>
                    <div className="flex justify-between gap-3">
                      <dt>Prompt</dt>
                      <dd className="text-right break-all" style={{ color: 'var(--text)' }}>{entry.handwritingTranscription.promptId}</dd>
                    </div>
                  </>}
                  {entry.editHistory && entry.editHistory.length > 0 && (
                    <div className="flex justify-between gap-3">
                      <dt>Edits</dt>
                      <dd style={{ color: 'var(--text)' }}>{entry.editHistory.length}</dd>
                    </div>
                  )}
                </dl>

                <div className="mt-3 border-t pt-3" style={{ borderColor: 'var(--hairline)' }}>
                  {!confirmingDelete ? (
                    <div className="flex flex-col gap-0.5">
                      <button
                        type="button"
                        onClick={() => {
                          setOptionsOpen(false)
                          setEditing(true)
                        }}
                        className="flex items-center gap-2.5 rounded-lg px-1.5 py-2 font-sans text-sm transition-opacity hover:opacity-70"
                        style={{ color: 'var(--text)' }}
                      >
                        <Pencil size={16} strokeWidth={1.75} />
                        Edit entry
                      </button>
                      <button
                        type="button"
                        onClick={() => setConfirmingDelete(true)}
                        className="flex items-center gap-2.5 rounded-lg px-1.5 py-2 font-sans text-sm transition-opacity hover:opacity-70"
                        style={{ color: 'var(--danger)' }}
                      >
                        <Trash2 size={16} strokeWidth={1.75} />
                        Delete entry
                      </button>
                    </div>
                  ) : (
                    <div className="flex flex-col gap-2">
                      <p className="font-sans text-[13px]" style={{ color: 'var(--text)' }}>
                        Delete this entry? This can’t be undone.
                      </p>
                      {deleteError && (
                        <p className="font-sans text-xs" style={{ color: 'var(--danger)' }}>
                          {deleteError}
                        </p>
                      )}
                      <div className="flex items-center gap-2">
                        <button
                          type="button"
                          onClick={handleDelete}
                          disabled={deleting}
                          className="flex flex-1 items-center justify-center gap-1.5 rounded-lg px-3 py-1.5 font-sans text-sm font-semibold text-white transition-opacity hover:opacity-90 disabled:opacity-60"
                          style={{ background: 'var(--danger)' }}
                        >
                          {deleting && <Loader2 size={13} className="animate-spin" strokeWidth={2.5} />}
                          {deleting ? 'Deleting…' : 'Delete'}
                        </button>
                        <button
                          type="button"
                          onClick={() => {
                            setConfirmingDelete(false)
                            setDeleteError(null)
                          }}
                          disabled={deleting}
                          className="rounded-lg px-3 py-1.5 font-sans text-sm font-semibold transition-opacity hover:opacity-70 disabled:opacity-40"
                          style={{ color: 'var(--text2)' }}
                        >
                          Cancel
                        </button>
                      </div>
                    </div>
                  )}
                </div>
              </div>
            )}
          </div>
        </div>
      </header>

      {analyzing && (
        <div
          className="flex items-center gap-2 rounded-2xl px-4 py-2.5"
          style={{ background: 'var(--accentSoft)', color: 'var(--accentDeep)' }}
        >
          <Loader2 size={14} className="animate-spin" strokeWidth={2.25} />
          <span className="font-sans text-xs font-medium">Analyzing your entry…</span>
        </div>
      )}

      <nav className="flex gap-5 border-b" style={{ borderColor: 'var(--hairline)' }}>
        {TABS.map(({ key, label }) => {
          const active = tab === key
          return (
            <button
              key={key}
              type="button"
              onClick={() => onTabChange(key)}
              className="relative pb-2.5 font-sans text-sm font-semibold transition-colors"
              style={{ color: active ? 'var(--accent)' : 'var(--text2)' }}
            >
              {label}
              {active && (
                <span
                  className="absolute inset-x-0 -bottom-px h-[2px] rounded-full"
                  style={{ background: 'var(--accent)' }}
                />
              )}
            </button>
          )
        })}
      </nav>

      {tab === 'main' && (
        <MainTab
          entry={entry}
          analyzing={analyzing}
          exclude={exclude}
          onToggleExclude={handleToggleExclude}
          fetchState={summaryFetches[entryId]}
          onRegenerate={() => runSummaryFetch(entryId)}
        />
      )}
      {/* Pro surface (design §2). Gated at the call site, not inside the panel,
          because the panel fires generation from an effect on mount: a free user
          must never reach that request and collect a 402. */}
      {tab === 'map' && (
        <ProGate
          feature="The cognitive map"
          blurb="Argo reads an entry and draws the shape of your thinking in it: the beats, and how they connect."
        >
          <CognitiveMapPanel entry={entry} />
        </ProGate>
      )}
      {tab === 'insights' && <InsightsTab entry={entry} analyzing={analyzing} />}
      {tab === 'prompts' && <PromptsTab entry={entry} analyzing={analyzing} />}
      {tab === 'related' && (
        <RelatedTab fetchState={relatedFetches[entryId]} onRetry={() => runRelatedFetch(entryId)} />
      )}

      {editing && <EntryEditModal entry={entry} onClose={() => setEditing(false)} />}
    </div>
  )
}

/** Decrypt handwritten page thumbnails in the browser; object URLs never leave this view. */
function HandImageGrid({ entry }: { entry: JournalEntry }) {
  const images = entry.media.filter((item) => item.kind === 'image')
  const previewKeys = images.map((item) => item.thumbnailS3Key ?? item.s3Key)
  const keySignature = previewKeys.join('\n')
  const [previews, setPreviews] = useState<Record<string, string>>({})
  const [openPage, setOpenPage] = useState<{ index: number; url: string } | null>(null)
  const mounted = useRef(false)

  useEffect(() => {
    mounted.current = true
    return () => { mounted.current = false }
  }, [])

  useEffect(() => {
    let cancelled = false
    const ownedURLs: string[] = []
    setPreviews({})
    const dek = getCachedDEK()
    if (dek && previewKeys.length) {
      void (async () => {
        try {
          const { urls } = await fetchViewUrls(previewKeys)
          const signed = new Map(urls.map(({ s3Key, viewUrl }) => [s3Key, viewUrl]))
          await Promise.all(previewKeys.map(async (key) => {
            const viewUrl = signed.get(key)
            if (!viewUrl) return
            try {
              const objectURL = await fetchDecryptedObjectUrl(dek, viewUrl, 'image/jpeg')
              if (cancelled) URL.revokeObjectURL(objectURL)
              else {
                ownedURLs.push(objectURL)
                setPreviews((current) => ({ ...current, [key]: objectURL }))
              }
            } catch { /* Keep an unavailable-page placeholder. */ }
          }))
        } catch { /* A failed media request must not hide the transcription. */ }
      })()
    }
    return () => {
      cancelled = true
      ownedURLs.forEach((url) => URL.revokeObjectURL(url))
    }
  // keySignature is the stable value of previewKeys for this entry.
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [entry.id, keySignature])

  useEffect(() => {
    if (!openPage) return
    const { url, index } = openPage
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') closePage()
    }
    window.addEventListener('keydown', onKeyDown)
    return () => {
      window.removeEventListener('keydown', onKeyDown)
      if (url !== previews[previewKeys[index]]) URL.revokeObjectURL(url)
    }
  // The page URL owns its cleanup; preview URL cleanup is handled above.
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [openPage])

  async function showPage(index: number) {
    const item = images[index]
    const preview = previews[previewKeys[index]]
    if (!item) return
    if (item.s3Key === previewKeys[index] && preview) {
      setOpenPage({ index, url: preview })
      return
    }
    const dek = getCachedDEK()
    if (!dek) return
    try {
      const { urls } = await fetchViewUrls([item.s3Key])
      const signed = urls.find(({ s3Key }) => s3Key === item.s3Key)
      if (!signed) return
      const url = await fetchDecryptedObjectUrl(dek, signed.viewUrl, 'image/jpeg')
      if (mounted.current) setOpenPage({ index, url })
      else URL.revokeObjectURL(url)
    } catch { /* Preserve the thumbnail when the full page is unavailable. */ }
  }

  function closePage() {
    setOpenPage(null)
  }

  if (!images.length) return null
  return (
    <>
      <div className="grid grid-cols-6 gap-1" aria-label="Handwritten pages">
        {images.map((item, index) => (
          <button key={`${item.s3Key}-${index}`} type="button" onClick={() => void showPage(index)}
            className="aspect-[3/4] overflow-hidden rounded border"
            style={{ background: 'var(--surfaceAlt)', borderColor: 'var(--hairline)' }}
            aria-label={`Open handwritten page ${index + 1}`}>
            {previews[previewKeys[index]] ? (
              // A decrypted blob URL is local to this browser session.
              // eslint-disable-next-line @next/next/no-img-element
              <img src={previews[previewKeys[index]]} alt="" className="h-full w-full object-cover" />
            ) : <span className="text-xs" style={{ color: 'var(--text2)' }}>{index + 1}</span>}
          </button>
        ))}
      </div>
      {openPage && (
        <div role="dialog" aria-modal="true" aria-label={`Handwritten page ${openPage.index + 1}`}
          className="fixed inset-0 z-50 flex items-center justify-center bg-black/90 p-4"
          onClick={closePage}>
          <button type="button" onClick={closePage} aria-label="Close page"
            className="absolute right-4 top-4 rounded-full bg-white p-2 text-black">×</button>
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img src={openPage.url} alt={`Handwritten page ${openPage.index + 1}`}
            className="max-h-full max-w-full object-contain" onClick={(event) => event.stopPropagation()} />
        </div>
      )}
    </>
  )
}

function MainTab({
  entry,
  analyzing,
  exclude,
  onToggleExclude,
  fetchState,
  onRegenerate,
}: {
  entry: JournalEntry
  analyzing: boolean
  exclude: boolean
  onToggleExclude: () => void
  fetchState: SummaryFetchState | undefined
  onRegenerate: () => void
}) {
  const [summaryOpen, setSummaryOpen] = useState(true)
  const storedSummaryText = entry.summary?.text
  // The on-demand/regenerated result (once loaded) always wins over the
  // stored value, it's strictly fresher (Regenerate only ever runs against
  // a stale stored summary; the initial lazy fetch only ever runs when there
  // was no stored summary at all).
  const displayText = fetchState?.status === 'loaded' ? fetchState.text : storedSummaryText
  // A `loading` fetch alongside an existing stored summary can only be a
  // Regenerate in flight (the lazy auto-fetch never fires once a stored
  // summary exists), dim the old text and spin rather than blanking it.
  const regenerating = fetchState?.status === 'loading' && Boolean(storedSummaryText)
  const showSummaryCard = Boolean(displayText) || analyzing || fetchState?.status === 'loading' || fetchState?.status === 'error' || fetchState?.status === 'refused'
  const showRegenerate = isSummaryStale(entry)

  return (
    <div className="flex flex-col gap-6">
      {entry.type === 'hand' && <HandImageGrid key={entry.id} entry={entry} />}
      {showSummaryCard && (
        <div className="card p-4">
          <div className="flex w-full items-center justify-between gap-2">
            <button
              type="button"
              onClick={() => setSummaryOpen((o) => !o)}
              className="flex min-w-0 flex-1 items-center gap-2"
            >
              <span className="font-sans text-xs font-bold uppercase tracking-widest" style={{ color: 'var(--accent)' }}>
                AI Summary
              </span>
              <ChevronDown
                size={16}
                strokeWidth={2}
                style={{ color: 'var(--text2)', transform: summaryOpen ? 'rotate(180deg)' : undefined, transition: 'transform 0.15s' }}
              />
            </button>
            {showRegenerate && (
              <button
                type="button"
                onClick={onRegenerate}
                disabled={regenerating}
                className="flex shrink-0 items-center gap-1 rounded-full px-2.5 py-1 font-sans text-[11px] font-semibold transition-opacity disabled:opacity-50"
                style={{ color: 'var(--accent)', border: '1px solid var(--hairline)' }}
              >
                <RefreshCw size={11} strokeWidth={2.25} className={regenerating ? 'animate-spin' : ''} />
                Regenerate
              </button>
            )}
          </div>
          {summaryOpen && (
            <div className="mt-3" style={regenerating ? { opacity: 0.5 } : undefined}>
              {fetchState?.status === 'refused' ? (
                <div className="flex flex-col gap-3">
                  {displayText && (
                    <p className="serif whitespace-pre-wrap text-[15px] leading-relaxed" style={{ color: 'var(--text)' }}>
                      {displayText}
                    </p>
                  )}
                  <AIRefusalNotice refusal={fetchState.refusal} feature="The AI summary" />
                </div>
              ) : displayText ? (
                <p className="serif whitespace-pre-wrap text-[15px] leading-relaxed" style={{ color: 'var(--text)' }}>
                  {displayText}
                </p>
              ) : fetchState?.status === 'error' ? (
                <div className="flex items-center gap-2">
                  <p className="font-sans text-sm" style={{ color: 'var(--text2)' }}>
                    Couldn&rsquo;t generate summary
                  </p>
                  <button
                    type="button"
                    onClick={onRegenerate}
                    className="font-sans text-sm font-semibold underline"
                    style={{ color: 'var(--accent)' }}
                  >
                    Retry
                  </button>
                </div>
              ) : (
                <p className="font-sans text-sm" style={{ color: 'var(--text2)' }}>
                  Analyzing your entry…
                </p>
              )}
            </div>
          )}
        </div>
      )}

      {entry.type === 'hand' ? (
        <HandTranscript text={entry.content} />
      ) : (
        <p className="serif whitespace-pre-wrap text-[17px] leading-[1.8]" style={{ color: 'var(--text)' }}>
          {entry.content}
        </p>
      )}

      <label className="flex cursor-pointer items-center justify-between gap-4 border-t pt-4" style={{ borderColor: 'var(--hairline)' }}>
        <span className="font-sans text-sm" style={{ color: 'var(--text)' }}>
          Exclude from shareable insights
        </span>
        <button
          type="button"
          role="switch"
          aria-checked={exclude}
          onClick={onToggleExclude}
          className="relative h-6 w-10 shrink-0 rounded-full transition-colors"
          style={{ background: exclude ? 'var(--accent)' : 'var(--hairline2)' }}
        >
          <span
            className="absolute top-0.5 h-5 w-5 rounded-full bg-white shadow transition-transform"
            style={{ transform: exclude ? 'translateX(18px)' : 'translateX(2px)' }}
          />
        </button>
      </label>
    </div>
  )
}

function InsightsTab({ entry, analyzing }: { entry: JournalEntry; analyzing: boolean }) {
  const insightsText = entry.insights?.text
  if (insightsText) {
    return (
      <p className="serif whitespace-pre-wrap text-[16px] leading-relaxed" style={{ color: 'var(--text)' }}>
        {insightsText}
      </p>
    )
  }
  if (analyzing) {
    return (
      <p className="font-sans text-sm" style={{ color: 'var(--text2)' }}>
        Analyzing your entry…
      </p>
    )
  }
  return <EmptyState title="No insights yet" message="Insights appear here once your entry has been analyzed." />
}

function PromptsTab({ entry, analyzing }: { entry: JournalEntry; analyzing: boolean }) {
  const items = entry.prompts?.items.slice(0, 5) ?? []
  if (items.length > 0) {
    return (
      <div className="flex flex-col gap-3">
        {items.map((prompt, i) => (
          <a
            key={i}
            href={`/create?prompt=${encodeURIComponent(prompt)}`}
            className="card flex items-center justify-between gap-3 p-4"
          >
            <p className="serif text-[15px] italic leading-snug" style={{ color: 'var(--text)' }}>
              &ldquo;{prompt}&rdquo;
            </p>
            <ArrowRight size={16} strokeWidth={2} style={{ color: 'var(--accent)' }} className="shrink-0" />
          </a>
        ))}
      </div>
    )
  }
  if (analyzing) {
    return (
      <p className="font-sans text-sm" style={{ color: 'var(--text2)' }}>
        Writing prompts…
      </p>
    )
  }
  return <EmptyState title="No prompts yet" message="Follow-up prompts appear here once your entry has been analyzed." />
}

function RelatedTab({
  fetchState,
  onRetry,
}: {
  fetchState: RelatedFetchState | undefined
  onRetry: () => void
}) {
  if (!fetchState || fetchState.status === 'loading') {
    return (
      <div className="flex flex-col gap-3">
        <p className="flex items-center gap-2 font-sans text-sm" style={{ color: 'var(--text2)' }}>
          <Loader2 size={14} className="animate-spin" strokeWidth={2.25} />
          Finding connections…
        </p>
        <SkeletonRow />
        <SkeletonRow />
      </div>
    )
  }

  if (fetchState.status === 'error') {
    return (
      <EmptyState
        title="Couldn't load related entries"
        message="Please try again."
        actionLabel="Retry"
        onAction={onRetry}
      />
    )
  }

  if (fetchState.items.length === 0) {
    return (
      <EmptyState
        title="No related entries yet"
        message="Write a few more entries to discover connections."
      />
    )
  }

  return (
    <div className="flex flex-col gap-3">
      {fetchState.items.slice(0, 20).map((related) => (
        <Link
          key={related.journalId}
          href={`/journal/${related.journalId}`}
          className="card flex flex-col gap-1.5 p-4"
        >
          <div className="flex items-start justify-between gap-3">
            <p className="serif min-w-0 flex-1 truncate text-[15px] font-semibold" style={{ color: 'var(--text)' }}>
              {related.title || 'Untitled'}
            </p>
            <TypePill type={related.type} className="shrink-0" />
          </div>
          <p className="font-sans text-xs font-medium" style={{ color: 'var(--text2)' }}>
            {formatEntryDateTime(new Date(related.date))}
          </p>
          {related.snippet && (
            <p className="line-clamp-2 font-sans text-sm" style={{ color: 'var(--text2)' }}>
              {truncatePreview(related.snippet)}
            </p>
          )}
        </Link>
      ))}
    </div>
  )
}

function DetailSkeleton() {
  return (
    <div className="flex flex-col gap-5">
      <Skeleton className="h-8 w-3/4" />
      <Skeleton className="h-4 w-1/2" />
      <div className="flex flex-col gap-3">
        <Skeleton className="h-4 w-full" />
        <Skeleton className="h-4 w-full" />
        <Skeleton className="h-4 w-5/6" />
        <Skeleton className="h-4 w-full" />
        <Skeleton className="h-4 w-2/3" />
      </div>
    </div>
  )
}
