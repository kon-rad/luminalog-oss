'use client'

import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { useEffect, useRef, useState } from 'react'
import { apiPost } from '@/lib/api/client'
import { vaultRoute } from '@/lib/data/runtime'
import { useSession } from '@/lib/session/session-context'
import { createChat, streamChats, loadMoreChats, deleteChat } from '@/lib/vault/repo/chats'
import type { Chat, ChatKind } from '@/lib/firestore/models'

interface Profile {
  id: string
  name: string
  kind: string
  tagline: string
  description: string
  backstory?: string[]
  openingLine: string
  tags: string[]
  thumbnail?: string
  credits?: { source: string; author: string; license: string; licenseURL?: string }[]
  avatarURL?: string
  images: string[]
}

function profileGroup(kind: string) {
  if (kind === 'public_domain') return 'Literary'
  if (kind === 'historical') return 'Historical'
  if (kind === 'living' || kind === 'public_figure') return 'Public figures'
  return 'Fictional'
}

export default function Page() {
  const { uid } = useSession()
  return uid ? <Directory uid={uid} key={uid} /> : null
}

function Directory({ uid }: { uid: string }) {
  const router = useRouter()
  const [people, setPeople] = useState<Profile[]>()
  const [history, setHistory] = useState<Chat[]>([])
  const [query, setQuery] = useState('')
  const [sort, setSort] = useState('A–Z')
  const [next, setNext] = useState(false)
  const [pageError, setPageError] = useState(false)
  const [pageBusy, setPageBusy] = useState(false)
  const sentinel = useRef<HTMLButtonElement>(null)
  const pending = useRef<AbortController | null>(null)
  const [filter, setFilter] = useState('All')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const [retry, setRetry] = useState(0)
  const [more, setMore] = useState(true)
  const [remove, setRemove] = useState('')
  async function vault() {
    const session = await vaultRoute(s => s)
    if (!session || session.disposed || session.uid !== uid) throw new Error('Vault unavailable')
    return session
  }

  useEffect(() => {
    let active = true
    let unsubscribe: (() => void) | undefined
    setError('')
    void vaultRoute(s => s).then(async session => {
      if (!active) return
      if (!session || session.uid !== uid) {
        setError('Companions require a portable vault account.')
        return
      }
      unsubscribe = streamChats(session, uid, rows => {
        if (active) setHistory(rows.filter(c => c.personaId && c.userId === uid))
      }, () => { if (active) setError('Couldn’t load conversation history.') })
    }).catch(() => { if (active) setError('Couldn’t load companions. Check your connection and unlock your vault.') })
    return () => { active = false; unsubscribe?.() }
  }, [retry, uid])

  async function start(person: Profile, kind: ChatKind) {
    if (busy) return
    setBusy(true)
    setError('')
    try {
      const session = await vault()
      const id = await createChat(session, { kind, title: person.name, personaId: person.id })
      if (!session.disposed) router.push('/chats/companions/' + encodeURIComponent(id))
    } catch {
      setError('Couldn’t start this conversation. Please try again.')
      setBusy(false)
    }
  }

  async function fetchPage(previous: Profile[], search: string, group: string, order: string) {
    if (pending.current) return
    const controller = new AbortController()
    pending.current = controller
    setPageError(false)
    setPageBusy(true)
    try {
      const page = await apiPost<{ people: Profile[]; more: boolean }>('/api/personas/companions',
        { query: search, filter: group, sort: order, seen: previous.map(p => p.id) }, controller.signal)
      if (controller.signal.aborted) return
      setPeople([...previous, ...page.people])
      setNext(page.more)
    } catch {
      if (!controller.signal.aborted) setPageError(true)
    } finally {
      if (pending.current === controller) {
        pending.current = null
        setPageBusy(false)
      }
    }
  }

  useEffect(() => {
    setPeople(undefined)
    setPageError(false)
    setNext(false)
    const timer = setTimeout(() => void fetchPage([], query, filter, sort), query ? 250 : 0)
    return () => {
      clearTimeout(timer)
      pending.current?.abort()
      pending.current = null
    }
  }, [query, filter, sort, retry])

  useEffect(() => {
    if (!sentinel.current || !people || !next || pageBusy || pageError || !('IntersectionObserver' in window)) return
    const observer = new IntersectionObserver(entries => {
      if (entries.some(entry => entry.isIntersecting)) void fetchPage(people, query, filter, sort)
    }, { rootMargin: '250px' })
    observer.observe(sentinel.current)
    return () => observer.disconnect()
  }, [people, next, pageBusy, pageError, query, filter, sort])

  return <main className="app-page companion-page">
    <Link href="/chats" className="text-sm text-[var(--accentDeep)]">← Chats</Link>
    <h1 className="app-title">Companions</h1>
    <p className="text-sm text-[var(--text2)]">Browse original companions and portrayals of public figures. Each conversation starts without your journal, biography or memories.</p>
    {error && <div role="alert">{error} <button className="underline" onClick={() => setRetry(r => r + 1)}>Retry</button></div>}
    <details className="card p-4">
      <summary className="cursor-pointer font-medium">Your conversations</summary>
      {!history.length && <p className="mt-3 text-sm">No companion chats in this part of your history.</p>}
      {history.map(c => <div className="flex items-center justify-between gap-3 py-2" key={c.id}>
        <Link className="flex-1 py-2" href={'/chats/companions/' + encodeURIComponent(c.id)}>
          {c.title} · {c.kind === 'voice' ? 'Video call' : 'Chat'} · {c.lastMessageAt.toLocaleDateString()}
        </Link>
        {remove === c.id ? <>
          <button className="text-[var(--danger)]" onClick={() => void vault().then(s => deleteChat(s, c.id))
            .catch(() => setError('Couldn’t delete conversation.'))}>Confirm delete</button>
          <button onClick={() => setRemove('')}>Cancel</button>
        </> : <button onClick={() => setRemove(c.id)}>Delete</button>}
      </div>)}
      {more && <button className="min-h-11 underline" onClick={() => void vault().then(s => setMore(loadMoreChats(s)))
        .catch(() => setError('Couldn’t load older conversations.'))}>Load older conversations</button>}
    </details>
    <input type="search" aria-label="Search companions" placeholder="Name, place or interest" value={query}
      onChange={e => setQuery(e.target.value)} className="app-search" />
    <div className="app-filters" role="group" aria-label="Companion category">{['All', 'Fictional', 'Historical', 'Public figures', 'Literary'].map(label =>
      <button className="min-h-11 rounded-full border border-[var(--hairline)] px-4 aria-pressed:bg-[var(--accentSoft)]"
        key={label} aria-pressed={label === filter} onClick={() => setFilter(label)}>{label}</button>)}</div>
    <div className="app-filters items-center text-sm" role="group" aria-label="Sort companions">Sort by {['A–Z', 'Most popular'].map(order =>
      <button key={order} aria-pressed={sort === order} onClick={() => setSort(order)}
        className="min-h-11 rounded-full border border-[var(--hairline)] px-4 aria-pressed:bg-[var(--accentSoft)]">{order}</button>)}</div>
    {!people && !error && !pageError && <p role="status">Loading companions…</p>}
    {people?.length === 0 && <p>No companions found. Try a different place or interest.</p>}
    {people?.map(p => <details className="card companion-card" key={p.id}>
      <summary className="cursor-pointer">
        {p.thumbnail && <img alt="" loading="lazy" referrerPolicy="no-referrer" src={p.thumbnail}
          className="float-left mr-3 h-14 w-14 rounded-full object-cover" />}
        <span className="serif text-lg font-semibold">{p.name}</span>
        <span className="ml-2 text-xs text-[var(--text2)]">{profileGroup(p.kind)}</span>
        <span className="mt-1 block text-sm text-[var(--text2)]">{p.tagline}</span>
      </summary>
      <div className="mt-4 clear-both flex flex-col gap-3">
        <div className="flex snap-x snap-mandatory gap-3 overflow-x-auto">
          {[...new Set([p.avatarURL, ...p.images])].map((url, index) => {
            const credit = p.credits?.[index]
            return url && <figure key={url} className="w-full max-w-md shrink-0 snap-start">
              <a href={url} target="_blank" rel="noreferrer">
                <img alt={`${p.name}, image ${index + 1}`} className="h-80 w-full rounded-lg object-contain"
                  loading="lazy" referrerPolicy="no-referrer" src={url} />
              </a>
              {credit && <figcaption className="mt-1 text-xs text-[var(--text2)]">
                <a href={credit.source} target="_blank" rel="noreferrer">{credit.author}</a> · {' '}
                {credit.licenseURL ? <a href={credit.licenseURL} target="_blank" rel="noreferrer">{credit.license}</a>
                  : credit.license} · Resized
              </figcaption>}
            </figure>
          })}
        </div>
        <p>{p.description}</p>
        {p.backstory?.length && <details>
          <summary className="cursor-pointer py-2 font-semibold">Backstory</summary>
          {p.backstory.map((paragraph, index) => <p className="mt-3" key={index}>{paragraph}</p>)}
        </details>}
        <p className="serif italic">“{p.openingLine}”</p>
        <p className="text-sm text-[var(--text2)]">Standard animation runs on this device. Hosted voice counts toward AI usage. Premium video requires confirmation.</p>
        <div className="flex gap-3">
          {(['text', 'voice'] as const).map(kind => <button key={kind} disabled={busy} onClick={() => void start(p, kind)}
            className="min-h-11 rounded-md bg-[var(--accentSoft)] px-5 font-medium text-[var(--accentDeep)] disabled:opacity-50">
            {kind === 'text' ? 'Chat' : 'Video call'}
          </button>)}
        </div>
      </div>
    </details>)}
    {(next || pageError) && <button ref={sentinel} className="min-h-11 underline" disabled={pageBusy}
      onClick={() => void fetchPage(people ?? [], query, filter, sort)}>
      {pageError ? 'Couldn’t load personas. Retry' : pageBusy ? 'Loading…' : 'Load more personas'}
    </button>}
  </main>
}
