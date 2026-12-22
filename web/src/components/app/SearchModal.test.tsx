/**
 * Renders <SearchModal> into real DOM. The API client and vault point reads
 * are stubbed; ranking references, owner checks, batching and passage
 * extraction run for real against encrypted fixtures.
 *
 * @vitest-environment jsdom
 */
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest'
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { Timestamp } from 'firebase/firestore'
import { encryptField } from '@/lib/crypto/envelope'
import { AAD } from '@/lib/crypto/aad'

const world = vi.hoisted(() => ({
  uid: 'alice' as string | null,
  dek: null as CryptoKey | null,
  post: vi.fn(),
  getDoc: vi.fn(),
  getDocs: vi.fn(),
  onSnapshot: vi.fn(),
  docs: {} as Record<string, Record<string, unknown>>,
}))

vi.mock('@/lib/data/runtime', () => ({
  vaultRoute: (read: Function) => read({ uid: world.uid }),
}))
vi.mock('@/lib/vault/repo/journals', () => ({
  getEntries: async ({ uid }: { uid: string }, ids: string[]) => {
    const { decodeEntry } = await import('@/lib/firestore/codec')
    const entries = []
    for (const id of ids) {
      const snap = await world.getDoc({ path: `journals/${id}` })
      if (snap.exists() && snap.data().userId === uid) {
        entries.push(await decodeEntry(id, snap.data(), world.dek!))
      }
    }
    return entries
  },
}))

vi.mock('next/link', () => ({
  default: ({ href, children, ...rest }: { href: string; children: React.ReactNode }) => <a href={href} {...rest}>{children}</a>,
}))
vi.mock('@/lib/auth-context', () => ({ useAuth: () => ({ user: world.uid ? { uid: world.uid } : null }) }))
vi.mock('@/lib/firebase', () => ({
  auth: { get currentUser() { return world.uid ? { uid: world.uid } : null } },
  db: {},
}))
vi.mock('@/lib/crypto/dek', () => ({ getCachedDEK: () => world.dek }))
vi.mock('@/lib/api/client', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/api/client')>()),
  apiPost: (...args: unknown[]) => world.post(...args),
}))
vi.mock('firebase/firestore', async (importOriginal) => ({
  ...(await importOriginal<typeof import('firebase/firestore')>()),
  doc: (_db: unknown, ...path: string[]) => ({ path: path.join('/') }),
  getDoc: (...args: unknown[]) => world.getDoc(...args),
  getDocs: (...args: unknown[]) => world.getDocs(...args),
  onSnapshot: (...args: unknown[]) => world.onSnapshot(...args),
}))

import SearchModal from './SearchModal'
import { ApiError, ProRequiredError } from '@/lib/api/client'

async function journal(userId: string, title: string, content: string, daysAgo: number) {
  return {
    userId, type: 'text', createdAt: Timestamp.fromMillis(Date.now() - daysAgo * 86400_000),
    title: await encryptField(world.dek!, title, AAD.journalsTitle),
    content: await encryptField(world.dek!, content, AAD.journalsContent),
  }
}

function deferred<T>() {
  let resolve!: (value: T) => void
  const promise = new Promise<T>((r) => { resolve = r })
  return { promise, resolve }
}

function search(text: string) {
  fireEvent.change(screen.getByRole('textbox'), { target: { value: text } })
  fireEvent.click(screen.getByRole('button', { name: 'Search' }))
}

const online = (value: boolean) => Object.defineProperty(window.navigator, 'onLine', { configurable: true, value })

beforeAll(async () => {
  world.dek = await crypto.subtle.importKey('raw', new Uint8Array(32), 'AES-GCM', false, ['encrypt', 'decrypt'])
})

beforeEach(async () => {
  world.uid = 'alice'
  online(true)
  world.post.mockReset()
  world.getDocs.mockReset()
  world.onSnapshot.mockReset()
  world.docs = {
    // Written three years ago: far outside any recent-history window.
    'journals/old-trip': await journal('alice', 'Lisbon', 'x'.repeat(500) + 'We watched the tram climb the hill at dusk.' + 'y'.repeat(200), 1100),
    'journals/garden': await journal('alice', 'Garden', 'Planted tomatoes by the south wall.', 2),
    'journals/foreign': await journal('mallory', 'Not yours', 'Someone else wrote this.', 1),
  }
  world.getDoc.mockReset().mockImplementation(async (ref: { path: string }) => {
    const data = world.docs[ref.path]
    return { exists: () => !!data, data: () => data }
  })
})

afterEach(cleanup)

describe('SearchModal', () => {
  it('shows one Search field and nothing about keyword or semantic modes', () => {
    render(<SearchModal open onClose={() => {}} />)
    expect(screen.getAllByRole('textbox')).toHaveLength(1)
    expect(screen.queryByText(/keyword|semantic|meaning/i)).toBeNull()
    expect(document.body.innerHTML).not.toMatch(/keyword|semantic/i)
  })

  it('shows a hit outside recent history, ranked, one row per entry, with the decrypted passage', async () => {
    world.post.mockResolvedValue({
      hits: [
        { entryId: 'garden', chunkIndex: 0, score: 0.4 },
        { entryId: 'old-trip', chunkIndex: 0, score: 0.5 },
        { entryId: 'old-trip', chunkIndex: 1, score: 0.9, revision: 3 },
        { entryId: 'old-trip', chunkIndex: 7, score: 0.99 }, // stale chunk index
        { entryId: 'foreign', chunkIndex: 0, score: 0.95 }, // another owner
        { entryId: 'gone', chunkIndex: 0, score: 0.93 }, // deleted
        { entryId: 'chat:thread', chunkIndex: 0, score: 0.92 }, // not a journal entry
        { entryId: 'a/b', chunkIndex: 0, score: 0.91 }, // malformed
        { entryId: 'garden', chunkIndex: -1, score: 0.9 }, // malformed
      ],
    })
    const onClose = vi.fn()
    render(<SearchModal open onClose={onClose} />)
    search('  evening by the tram  ')

    const rows = await screen.findAllByRole('link')
    expect(rows.map((row) => row.getAttribute('href'))).toEqual(['/journal/old-trip', '/journal/garden'])
    expect(rows[0].textContent).toContain('Lisbon')
    expect(rows[0].textContent).toContain('tram climb the hill')
    expect(rows[1].textContent).toContain('Planted tomatoes')
    expect(screen.queryByText(/Not yours|Someone else/)).toBeNull()
    expect(screen.queryByText(/may be missing/)).toBeNull()

    // One call, to the chunk route only, with the journal contract.
    expect(world.post).toHaveBeenCalledTimes(1)
    expect(world.post).toHaveBeenCalledWith('/api/rag/search', { queryText: 'evening by the tram', topK: 50, scope: 'journal' }, undefined)
    // Only referenced entries are read, by id. The library is never listed.
    expect(world.getDoc.mock.calls.map(([ref]) => ref.path).sort()).toEqual(
      ['journals/foreign', 'journals/garden', 'journals/gone', 'journals/old-trip'])
    expect(world.getDocs).not.toHaveBeenCalled()
    expect(world.onSnapshot).not.toHaveBeenCalled()

    fireEvent.click(rows[0])
    expect(onClose).toHaveBeenCalled()
  })

  it('never calls the old keyword or semantic routes', async () => {
    world.post.mockResolvedValue({ hits: [] })
    render(<SearchModal open onClose={() => {}} />)
    search('tram')
    await screen.findByText('No results')
    for (const [path] of world.post.mock.calls) {
      expect(path).toBe('/api/rag/search')
      expect(path).not.toMatch(/keyword|semantic/)
    }
  })

  it('shows an empty result for no matches and substitutes nothing', async () => {
    world.post.mockResolvedValue({ hits: [], available: true, indexComplete: true })
    render(<SearchModal open onClose={() => {}} />)
    search('zeppelin')
    expect(await screen.findByText('No results')).toBeTruthy()
    expect(screen.queryAllByRole('link')).toHaveLength(0)
    expect(screen.queryByRole('button', { name: 'Retry' })).toBeNull()
    expect(world.getDoc).not.toHaveBeenCalled()
    expect(world.getDocs).not.toHaveBeenCalled()
  })

  it('tells unavailable apart from empty: available false shows Retry, not "No results"', async () => {
    world.post.mockResolvedValue({ hits: [], available: false })
    render(<SearchModal open onClose={() => {}} />)
    search('tram')
    expect(await screen.findByText('Search unavailable')).toBeTruthy()
    expect(screen.queryByText('No results')).toBeNull()
    expect(screen.getByRole('button', { name: 'Retry' })).toBeTruthy()
    expect(world.getDoc).not.toHaveBeenCalled()
  })

  it('shows unavailable with Retry on a network error and on a server error', async () => {
    world.post.mockRejectedValueOnce(new TypeError('Failed to fetch'))
    render(<SearchModal open onClose={() => {}} />)
    search('tram')
    expect(await screen.findByText('Search unavailable')).toBeTruthy()

    world.post.mockRejectedValueOnce(new ApiError(502, 'upstream_unreachable'))
    fireEvent.click(screen.getByRole('button', { name: 'Retry' }))
    await waitFor(() => expect(world.post).toHaveBeenCalledTimes(2))
    expect(await screen.findByText('Search unavailable')).toBeTruthy()
    expect(world.getDocs).not.toHaveBeenCalled()
  })

  it('offline shows unavailable without calling the service, and Retry works once back online', async () => {
    online(false)
    world.post.mockResolvedValue({ hits: [{ entryId: 'garden', chunkIndex: 0, score: 0.7 }] })
    render(<SearchModal open onClose={() => {}} />)
    search('tomatoes')
    expect(await screen.findByText('Search unavailable')).toBeTruthy()
    expect(world.post).not.toHaveBeenCalled()
    expect(world.getDoc).not.toHaveBeenCalled()

    online(true)
    fireEvent.click(screen.getByRole('button', { name: 'Retry' }))
    const row = await screen.findByRole('link')
    expect(row.getAttribute('href')).toBe('/journal/garden')
    expect(world.post).toHaveBeenCalledTimes(1)
  })

  it('notes that results may be missing while the index is incomplete', async () => {
    world.post.mockResolvedValue({ hits: [{ entryId: 'garden', chunkIndex: 0, score: 0.7 }], indexComplete: false })
    render(<SearchModal open onClose={() => {}} />)
    search('tomatoes')
    await screen.findByRole('link')
    expect(screen.getByText(/some results may be missing/)).toBeTruthy()
  })

  it('explains a consent refusal and never opts in or retries by itself', async () => {
    world.post.mockRejectedValue(new ApiError(403, 'AI data-sharing consent required'))
    render(<SearchModal open onClose={() => {}} />)
    search('tram')
    expect(await screen.findByText('Search is turned off')).toBeTruthy()
    expect(screen.getByText(/AI data sharing is off/)).toBeTruthy()
    expect(screen.queryByRole('button', { name: /Retry|Turn on|Enable|Allow/ })).toBeNull()
    expect(world.post).toHaveBeenCalledTimes(1)
    expect(world.getDoc).not.toHaveBeenCalled()
  })

  it('explains a plan restriction', async () => {
    world.post.mockRejectedValue(new ProRequiredError('/api/rag/search'))
    render(<SearchModal open onClose={() => {}} />)
    search('tram')
    expect(await screen.findByText('Search is part of Argo Pro')).toBeTruthy()
    expect(screen.getByRole('link', { name: 'See plans' }).getAttribute('href')).toBe('/pricing')
    expect(world.post).toHaveBeenCalledTimes(1)
  })

  it('ignores the response to a superseded query', async () => {
    const first = deferred<unknown>()
    world.post.mockReturnValueOnce(first.promise)
      .mockResolvedValueOnce({ hits: [{ entryId: 'garden', chunkIndex: 0, score: 0.7 }] })
    render(<SearchModal open onClose={() => {}} />)
    search('tram')
    search('tomatoes')
    expect((await screen.findByRole('link')).getAttribute('href')).toBe('/journal/garden')

    await act(async () => {
      first.resolve({ hits: [{ entryId: 'old-trip', chunkIndex: 1, score: 0.9 }] })
      await first.promise
      await new Promise((r) => setTimeout(r, 20))
    })
    expect(screen.getAllByRole('link').map((row) => row.getAttribute('href'))).toEqual(['/journal/garden'])
    expect(screen.queryByText('Lisbon')).toBeNull()
  })

  it('discards a late response after sign-out', async () => {
    const pending = deferred<unknown>()
    world.post.mockReturnValueOnce(pending.promise)
    const view = render(<SearchModal open onClose={() => {}} />)
    search('tram')
    await screen.findByText('Searching…')

    world.uid = null
    view.rerender(<SearchModal open onClose={() => {}} />)
    await act(async () => {
      pending.resolve({ hits: [{ entryId: 'old-trip', chunkIndex: 1, score: 0.9 }] })
      await pending.promise
      await new Promise((r) => setTimeout(r, 20))
    })
    expect(screen.queryAllByRole('link')).toHaveLength(0)
    expect(screen.queryByText('Lisbon')).toBeNull()
    expect(screen.queryByText(/tram climb/)).toBeNull()
    // The signed-out session never read an entry for the late reply.
    expect(world.getDoc).not.toHaveBeenCalled()
  })

  it('discards a late response after an account switch, even for an entry the old account owned', async () => {
    const pending = deferred<unknown>()
    world.post.mockReturnValueOnce(pending.promise)
    const view = render(<SearchModal open onClose={() => {}} />)
    search('tram')
    await screen.findByText('Searching…')

    world.uid = 'bob'
    view.rerender(<SearchModal open onClose={() => {}} />)
    await act(async () => {
      pending.resolve({ hits: [{ entryId: 'old-trip', chunkIndex: 1, score: 0.9 }] })
      await pending.promise
      await new Promise((r) => setTimeout(r, 20))
    })
    expect(screen.queryAllByRole('link')).toHaveLength(0)
    expect(screen.queryByText('Lisbon')).toBeNull()
    expect(world.getDoc).not.toHaveBeenCalled()
    expect((screen.getByRole('textbox') as HTMLInputElement).value).toBe('')
  })
})
