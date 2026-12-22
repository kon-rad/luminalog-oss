'use client'

import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { useEffect, useState } from 'react'
import { apiGet } from '@/lib/api/client'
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
  openingLine: string
  tags: string[]
  thumbnail?: string
  credits?: { source: string; author: string; license: string; licenseURL?: string }[]
  avatarURL?: string
  images: string[]
}

function profileGroup(kind: string) {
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
  const [limit, setLimit] = useState(60)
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
      const cards = await apiGet<Profile[]>('/api/personas/companions')
      if (!Array.isArray(cards)) throw new Error('Directory unavailable')
      if (active) setPeople(cards)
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

  const matches = people?.filter(p =>
    (filter === 'All' || filter === profileGroup(p.kind)) &&
    [p.name, p.tagline, p.description, ...p.tags].join(' ').toLocaleLowerCase().includes(query.trim().toLocaleLowerCase()))

  return <main className="flex flex-col gap-4 pb-24">
    <Link href="/chats" className="text-sm text-[var(--accentDeep)]">← Chats</Link>
    <h1 className="serif text-[26px] font-semibold">Companions</h1>
    <p className="text-sm text-[var(--text2)]">Browse original companions and portrayals of public figures. Each conversation starts without your journal, biography or memories.</p>
    {error && <div role="alert">{error} <button className="underline" onClick={() => setRetry(r => r + 1)}>Retry</button></div>}
    <details className="card p-4">
      <summary className="cursor-pointer font-medium">Your conversations</summary>
      {!history.length && <p className="mt-3 text-sm">No companion chats in this part of your history.</p>}
      {history.map(c => <div className="flex items-center justify-between gap-3 py-2" key={c.id}>
        <Link className="flex-1 py-2" href={'/chats/companions/' + encodeURIComponent(c.id)}>
          {c.title} · {c.kind === 'voice' ? 'Call' : 'Chat'} · {c.lastMessageAt.toLocaleDateString()}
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
      onChange={e => setQuery(e.target.value)} className="card min-h-11 p-3" />
    <div className="flex flex-wrap gap-2">{['All', 'Fictional', 'Historical', 'Public figures'].map(label =>
      <button className="min-h-11 rounded-full border border-[var(--hairline)] px-4 aria-pressed:bg-[var(--accentSoft)]"
        key={label} aria-pressed={label === filter} onClick={() => setFilter(label)}>{label}</button>)}</div>
    {!people && !error && <p role="status">Loading companions…</p>}
    {matches?.length === 0 && <p>No companions found. Try a different place or interest.</p>}
    {matches?.slice(0, limit).map(p => <details className="card p-4" key={p.id}>
      <summary className="cursor-pointer">
        {p.thumbnail && <img alt="" loading="lazy" referrerPolicy="no-referrer" src={p.thumbnail}
          className="mr-3 inline-block h-14 w-14 rounded-lg object-cover" />}
        <span className="serif text-lg font-semibold">{p.name}</span>
        <span className="ml-2 text-xs text-[var(--text2)]">{profileGroup(p.kind)}</span>
        <span className="mt-1 block text-sm text-[var(--text2)]">{p.tagline}</span>
      </summary>
      <div className="mt-4 flex flex-col gap-3">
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
        <p className="serif italic">“{p.openingLine}”</p>
        <p className="text-sm text-[var(--text2)]">Calls use browser speech services, which may process audio and replies online.</p>
        <div className="flex gap-3">
          {(['text', 'voice'] as const).map(kind => <button key={kind} disabled={busy} onClick={() => void start(p, kind)}
            className="min-h-11 rounded-lg bg-[var(--accentSoft)] px-5 font-medium text-[var(--accentDeep)] disabled:opacity-50">
            {kind === 'text' ? 'Chat' : 'Call'}
          </button>)}
        </div>
      </div>
    </details>)}
    {matches && matches.length > limit && <button className="min-h-11 underline" onClick={() => setLimit(n => n + 60)}>Show more personas</button>}
  </main>
}
