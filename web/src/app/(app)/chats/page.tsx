'use client'

import { useEffect, useState } from 'react'
import { useRouter } from 'next/navigation'
import Link from 'next/link'
import { AudioLines, BookText, Loader2, MessageCircle, SquarePen, Trash2, Search, UsersRound } from 'lucide-react'
import { useSession } from '@/lib/session/session-context'
import { createChat, deleteChat, streamChats } from '@/lib/data/chats'
import Card from '@/components/app/Card'
import EmptyState from '@/components/app/EmptyState'
import { SkeletonRow } from '@/components/app/Skeleton'
import type { Chat } from '@/lib/firestore/models'

/** `"just now"` / `"5m ago"` / `"3h ago"` / `"2d ago"`, falling back to a
 * short absolute date past a week, mirroring an inbox's relative timestamp
 * without pulling in a date library. */
function formatRelativeTime(date: Date): string {
  const diffSec = Math.round((Date.now() - date.getTime()) / 1000)
  if (diffSec < 60) return 'just now'
  const diffMin = Math.round(diffSec / 60)
  if (diffMin < 60) return `${diffMin}m ago`
  const diffHour = Math.round(diffMin / 60)
  if (diffHour < 24) return `${diffHour}h ago`
  const diffDay = Math.round(diffHour / 24)
  if (diffDay < 7) return `${diffDay}d ago`
  return new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric' }).format(date)
}

export default function ChatsPage() {
  const router = useRouter()
  const { uid } = useSession()

  // `null` = loading; array (possibly empty) once the first snapshot lands.
  const [chats, setChats] = useState<Chat[] | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [retryKey, setRetryKey] = useState(0)
  const [query,setQuery] = useState('')
  const [kind,setKind] = useState('All')
  const [creating, setCreating] = useState(false)
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null)
  const [deletingId, setDeletingId] = useState<string | null>(null)

  useEffect(() => {
    if (!uid) return
    setChats(null)
    setError(null)
    const unsubscribe = streamChats(
      uid,
      setChats,
      (err) => setError(err instanceof Error ? err.message : 'Something went wrong.'),
    )
    return unsubscribe
  }, [uid, retryKey])

  async function handleStartTextChat() {
    if (creating) return
    setCreating(true)
    try {
      const id = await createChat({ kind: 'text' })
      router.push(`/chats/${id}`)
    } catch (err) {
      console.error('[chats] createChat failed:', err)
      setCreating(false)
    }
  }

  async function handleConfirmDelete() {
    if (!confirmDeleteId) return
    const id = confirmDeleteId
    setDeletingId(id)
    try {
      await deleteChat(id)
      // The live subscription drops the row once the delete lands, so no local
      // state mutation needed here.
    } catch (err) {
      console.error('[chats] deleteChat failed:', err)
    } finally {
      setDeletingId(null)
      setConfirmDeleteId(null)
    }
  }

  const loading = chats === null && !error
  const loadError = error !== null
  const empty = !loading && !loadError && chats !== null && chats.length === 0

  const visible = chats?.filter(chat =>
    (kind === 'All' || (kind === 'Calls') === (chat.kind === 'voice')) &&
    [chat.title || 'New chat', chat.journalTitle].some(value => value?.toLocaleLowerCase().includes(query.trim().toLocaleLowerCase()))
  )

  return (
    <div className="app-page">
      <header className="flex flex-wrap items-center justify-between gap-2">
        <h1 className="app-title">Chats</h1>
        <div className="app-toolbar">
          <Link href="/chats/companions" className="app-back"><UsersRound size={18}/>Companions</Link>
          <button aria-label="New chat" type="button" onClick={handleStartTextChat} disabled={creating}>
            {creating ? <Loader2 className="animate-spin" size={20}/> : <SquarePen size={20}/>}
          </button>
        </div>
      </header>
      <div className="grid gap-2">
        <label className="app-search"><Search size={18}/>
          <input type="search" placeholder="Search chats" aria-label="Search chats" value={query} onChange={e=>setQuery(e.target.value)}/>
        </label>
        <div className="app-tabs" role="group" aria-label="Conversation type">
          {['All','Text','Calls'].map(tab=><button key={tab} aria-pressed={kind===tab} onClick={()=>setKind(tab)}>{tab}</button>)}
        </div>
      </div>
      {visible?.length===0 && !empty && !loadError && <div className="py-8 text-center">
        <p>No matching conversations</p>
        <button className="app-back" onClick={()=>{setKind('All');setQuery('')}}>Clear filters</button>
      </div>}
      {loading && (
        <div className="flex flex-col gap-3">
          {Array.from({ length: 4 }).map((_, i) => (
            <SkeletonRow key={i} />
          ))}
        </div>
      )}

      {loadError && (
        <EmptyState
          title="Couldn't load your chats"
          message={error ?? 'Please try again.'}
          actionLabel="Retry"
          onAction={() => setRetryKey((k) => k + 1)}
        />
      )}

      {empty && (
        <EmptyState
          title="Talk to your journal"
          message="Start a conversation with your AI, it remembers what you've written."
          actionLabel="Start Text Chat"
          onAction={handleStartTextChat}
        />
      )}

      {!loading && !loadError && !empty && (
        <div className="app-list">
          {visible?.map((chat) => (
            <ChatRow
              key={chat.id}
              chat={chat}
              deleting={deletingId === chat.id}
              onDeleteRequest={() => setConfirmDeleteId(chat.id)}
            />
          ))}
        </div>
      )}

      {confirmDeleteId && (
        <div
          className="fixed inset-0 z-50 flex items-center justify-center bg-black/40 px-4"
          onClick={() => !deletingId && setConfirmDeleteId(null)}
          role="presentation"
        >
          <div
            role="alertdialog"
            aria-modal="true"
            aria-label="Delete chat"
            className="w-full max-w-sm rounded-card p-5"
            style={{ background: 'var(--surface)', boxShadow: 'var(--shadowHover)' }}
            onClick={(e) => e.stopPropagation()}
          >
            <p className="serif text-lg font-semibold" style={{ color: 'var(--text)' }}>
              Delete this chat?
            </p>
            <p className="mt-1.5 font-sans text-sm" style={{ color: 'var(--text2)' }}>
              This removes the conversation and its messages. This can&rsquo;t be undone.
            </p>
            <div className="mt-5 flex justify-end gap-2">
              <button
                type="button"
                onClick={() => setConfirmDeleteId(null)}
                disabled={deletingId !== null}
                className="btn-ghost disabled:cursor-not-allowed disabled:opacity-50"
              >
                Cancel
              </button>
              <button
                type="button"
                onClick={handleConfirmDelete}
                disabled={deletingId !== null}
                className="bg-danger inline-flex items-center gap-2 rounded-btn px-5 py-2.5 font-sans text-sm font-semibold text-white transition-opacity disabled:cursor-not-allowed disabled:opacity-60"
              >
                {deletingId ? (
                  <Loader2 size={14} strokeWidth={2.25} className="animate-spin" />
                ) : (
                  <Trash2 size={14} strokeWidth={2} />
                )}
                Delete
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  )
}

function ChatRow({
  chat,
  deleting,
  onDeleteRequest,
}: {
  chat: Chat
  deleting: boolean
  onDeleteRequest: () => void
}) {
  const Icon = chat.kind === 'voice' ? AudioLines : MessageCircle
  const subtitle = chat.kind === 'voice' ? 'Voice call' : 'Text chat'
  const showJournalChip = Boolean(chat.journalTitle && chat.journalId)

  return (
    <Card className="chat-row group flex items-center gap-3">
      {/* The row link intentionally does NOT wrap the delete button below:
          a <button> nested inside an <a> is invalid HTML and would make the
          delete click also trigger navigation. The journal chip is rendered
          as plain (non-interactive) text for the same reason: this avoids
          any nested-anchor construct entirely. */}
      <Link href={`/chats/${chat.id}`} className="flex min-w-0 flex-1 items-center gap-3">
        <span
          className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full"
          style={{ background: 'var(--accentSoft)', color: 'var(--accentDeep)' }}
        >
          <Icon size={18} strokeWidth={1.75} />
        </span>
        <div className="min-w-0 flex-1">
          <p className="serif line-clamp-2 break-words text-lg font-semibold" style={{ color: 'var(--text)' }}>
            {chat.title || 'New chat'}
          </p>
          <div className="mt-0.5 flex min-w-0 items-center gap-2">
            <span className="shrink-0 font-sans text-xs" style={{ color: 'var(--text2)' }}>
              {subtitle} <span className="sm:hidden">· {formatRelativeTime(chat.lastMessageAt)}</span>
            </span>
            {showJournalChip && (
              <span
                className="inline-flex min-w-0 items-center gap-1 truncate rounded-full px-2 py-0.5 font-sans text-[11px] font-medium"
                style={{ background: 'var(--surfaceAlt)', color: 'var(--text2)', border: '1px solid var(--hairline)' }}
              >
                <BookText size={10} strokeWidth={2} className="shrink-0" />
                <span className="truncate">{chat.journalTitle}</span>
              </span>
            )}
          </div>
        </div>
        <span className="hidden sm:block shrink-0 font-sans text-xs" style={{ color: 'var(--text3)' }}>
          {formatRelativeTime(chat.lastMessageAt)}
        </span>
      </Link>
      <button
        type="button"
        onClick={onDeleteRequest}
        disabled={deleting}
        aria-label="Delete chat"
        className="flex h-11 w-11 shrink-0 items-center justify-center rounded-full text-[var(--text2)] hover:text-[var(--danger)] transition-opacity focus:opacity-100 group-hover:opacity-100 disabled:cursor-not-allowed disabled:opacity-50"
      >
        {deleting ? (
          <Loader2 size={16} strokeWidth={2} className="animate-spin" />
        ) : (
          <Trash2 size={16} strokeWidth={1.75} />
        )}
      </button>
    </Card>
  )
}
