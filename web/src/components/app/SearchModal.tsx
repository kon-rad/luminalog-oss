'use client'

// Search modal (design B.8b): an overlay opened from the Journal toolbar's
// Search button. One search field. On submit it asks the chunk search route
// for ranked references, resolves them in this unlocked browser, and renders
// one row per entry linking to `/journal/{id}` (closing the modal on navigate
// so the detail page is not left with the modal behind it). Browsing by date
// and type stays on the Journal page behind this modal.

import { useEffect, useRef, useState } from 'react'
import Link from 'next/link'
import { Loader2, Search, X } from 'lucide-react'
import { useAuth } from '@/lib/auth-context'
import { searchJournal, type JournalSearchItem } from '@/lib/search/journalSearch'
import type { AIRefusal } from '@/lib/credits/refusal'
import AIRefusalNotice from '@/components/app/AIRefusalNotice'
import TypePill from '@/components/app/TypePill'
import EmptyState from '@/components/app/EmptyState'
import { SkeletonRow } from '@/components/app/Skeleton'
import { formatEntryDateTime, truncatePreview } from '@/components/app/entryFormat'

type SearchState =
  | { status: 'idle' }
  | { status: 'loading' }
  | { status: 'results'; items: JournalSearchItem[]; partial: boolean }
  | { status: 'unavailable' }
  | { status: 'consent' }
  | { status: 'plan' }
  | { status: 'refused'; refusal: AIRefusal }

const MAX_QUERY_LENGTH = 500

interface SearchModalProps {
  open: boolean
  onClose: () => void
}

export default function SearchModal({ open, onClose }: SearchModalProps) {
  const { user } = useAuth()
  const uid = user?.uid ?? null
  const [query, setQuery] = useState('')
  const [state, setState] = useState<SearchState>({ status: 'idle' })
  const inputRef = useRef<HTMLInputElement>(null)
  // Every search takes the next number. A reply is applied only if its number
  // is still the latest, so a superseded query, a closed modal, a sign-out or
  // an account switch can never paint a late result.
  const latest = useRef(0)

  // Reset to a clean idle state and focus the input each time the modal
  // opens, and whenever the signed-in account changes: results belong to the
  // account that asked for them.
  useEffect(() => {
    latest.current += 1
    setQuery('')
    setState({ status: 'idle' })
    if (!open) return
    // Focus after the panel has actually mounted.
    const id = window.requestAnimationFrame(() => inputRef.current?.focus())
    return () => window.cancelAnimationFrame(id)
  }, [open, uid])

  // Escape closes. Client-only listener, attached only while open.
  useEffect(() => {
    if (!open) return
    const handleKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose()
    }
    window.addEventListener('keydown', handleKeyDown)
    return () => window.removeEventListener('keydown', handleKeyDown)
  }, [open, onClose])

  if (!open) return null

  const trimmed = query.trim()
  const tooLong = trimmed.length > MAX_QUERY_LENGTH

  function runSearch(q: string) {
    if (!uid || !q || q.length > MAX_QUERY_LENGTH) return
    const ticket = ++latest.current
    setState({ status: 'loading' })
    searchJournal(q, uid)
      .catch(() => ({ status: 'unavailable' as const }))
      .then((outcome) => {
        if (latest.current !== ticket) return
        // The account or key changed mid-flight: show nothing from it.
        setState(outcome.status === 'discarded' ? { status: 'idle' } : outcome)
      })
  }

  function handleSubmit(e?: React.FormEvent) {
    e?.preventDefault()
    runSearch(trimmed)
  }

  function handleClose() {
    onClose()
  }

  return (
    <div
      className="fixed inset-0 z-50 flex items-start justify-center bg-black/40 px-4 pb-6 pt-6 sm:pt-16"
      onClick={handleClose}
      role="presentation"
    >
      <div
        role="dialog"
        aria-modal="true"
        aria-label="Search your journal"
        className="flex max-h-full w-full max-w-lg flex-col rounded-card p-5"
        style={{ background: 'var(--surface)', boxShadow: 'var(--shadowHover)' }}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="mb-4 flex items-center justify-between gap-3">
          <h2 className="serif text-lg font-semibold" style={{ color: 'var(--text)' }}>
            Search
          </h2>
          <button
            type="button"
            onClick={handleClose}
            aria-label="Close search"
            className="flex h-8 w-8 items-center justify-center rounded-full"
            style={{ color: 'var(--text2)' }}
          >
            <X size={18} strokeWidth={1.75} />
          </button>
        </div>

        <form onSubmit={handleSubmit} className="flex flex-col gap-3">
          <div
            className="flex items-center gap-2 rounded-btn px-3 py-2.5"
            style={{ background: 'var(--surfaceAlt)', border: '1px solid var(--hairline)' }}
          >
            <Search size={16} strokeWidth={1.75} style={{ color: 'var(--text3)' }} />
            <input
              ref={inputRef}
              type="text"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="Search your journal…"
              aria-label="Search your journal"
              className="w-full flex-1 bg-transparent font-sans text-[15px] outline-none placeholder:text-[var(--text3)]"
              style={{ color: 'var(--text)' }}
            />
          </div>

          <div className="flex items-center justify-end gap-3">
            <button
              type="submit"
              disabled={!trimmed || tooLong}
              className="btn-amber disabled:cursor-not-allowed disabled:opacity-40"
            >
              Search
            </button>
          </div>

          {tooLong && (
            <p className="font-sans text-xs" style={{ color: 'var(--danger)' }}>
              Search queries are limited to {MAX_QUERY_LENGTH} characters.
            </p>
          )}
        </form>

        <div className="mt-4 min-h-[120px] flex-1 overflow-y-auto" aria-live="polite">
          <SearchResults state={state} query={trimmed} onClose={handleClose} onRetry={() => runSearch(trimmed)} />
        </div>
      </div>
    </div>
  )
}

function SearchResults({
  state,
  query,
  onClose,
  onRetry,
}: {
  state: SearchState
  query: string
  onClose: () => void
  onRetry: () => void
}) {
  if (state.status === 'idle') {
    return (
      <p className="px-1 py-8 text-center font-sans text-sm" style={{ color: 'var(--text2)' }}>
        Describe what you are looking for. Exact names and phrases may be missed.
      </p>
    )
  }

  if (state.status === 'loading') {
    return (
      <div className="flex flex-col gap-3">
        <p className="flex items-center gap-2 font-sans text-sm" style={{ color: 'var(--text2)' }}>
          <Loader2 size={14} className="animate-spin" strokeWidth={2.25} />
          Searching…
        </p>
        <SkeletonRow />
        <SkeletonRow />
      </div>
    )
  }

  if (state.status === 'refused') {
    return <AIRefusalNotice refusal={state.refusal} feature="Search" />
  }

  if (state.status === 'unavailable') {
    return (
      <EmptyState
        title="Search unavailable"
        message="Search could not be reached. Check your connection and try again. You can still browse your journal by date and type."
        actionLabel="Retry"
        onAction={onRetry}
      />
    )
  }

  if (state.status === 'consent') {
    return (
      <EmptyState
        title="Search is turned off"
        message="Search sends your query to Argo's hosted AI service, and AI data sharing is off for this account. It stays off until you turn it on in your privacy settings."
      />
    )
  }

  if (state.status === 'plan') {
    return (
      <div className="flex flex-col items-center">
        <EmptyState
          title="Search is part of Argo Pro"
          message="Your current plan does not include search. You can still browse your journal by date and type."
          className="pb-4"
        />
        <Link href="/pricing" onClick={onClose} className="font-sans text-sm font-semibold underline" style={{ color: 'var(--accent)' }}>
          See plans
        </Link>
      </div>
    )
  }

  const note = state.partial && (
    <p role="status" className="px-1 pb-1 font-sans text-xs" style={{ color: 'var(--text2)' }}>
      Your journal is still being indexed, so some results may be missing.
    </p>
  )

  if (state.items.length === 0) {
    return (
      <div className="flex flex-col">
        {note}
        <EmptyState title="No results" message={query ? `Nothing matched "${query}."` : 'Nothing matched your search.'} />
      </div>
    )
  }

  return (
    <div className="flex flex-col gap-3">
      {note}
      {state.items.map(({ entry, snippet }) => (
        <Link key={entry.id} href={`/journal/${entry.id}`} onClick={onClose} className="card flex flex-col gap-1.5 p-4">
          <div className="flex items-start justify-between gap-3">
            <p className="serif min-w-0 flex-1 truncate text-[15px] font-semibold" style={{ color: 'var(--text)' }}>
              {entry.title || 'Untitled'}
            </p>
            <TypePill type={entry.type} className="shrink-0" />
          </div>
          <p className="font-sans text-xs font-medium" style={{ color: 'var(--text2)' }}>
            {formatEntryDateTime(entry.createdAt)}
          </p>
          <p className="line-clamp-2 font-sans text-sm" style={{ color: 'var(--text2)' }}>
            {truncatePreview(snippet, 160)}
          </p>
        </Link>
      ))}
    </div>
  )
}
