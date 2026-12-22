/** @vitest-environment jsdom */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react'
import { Suspense } from 'react'
import ChatConversationPage from './page'

const mocks = vi.hoisted(() => ({
  id: 'c1', get: vi.fn(), send: vi.fn(), title: vi.fn(), history: vi.fn(), context: vi.fn(), save: vi.fn(), fresh: vi.fn(),
  rows: [{ id: 'turn', role: 'user', text: 'Synced turn', createdAt: new Date() }],
}))
vi.mock('next/navigation', () => ({ useParams: () => ({ chatId: mocks.id }), useRouter: () => ({ push: vi.fn() }) }))
vi.mock('firebase/firestore', () => ({ doc: vi.fn(), getDoc: mocks.get }))
vi.mock('@/lib/firebase', () => ({ db: {}, auth: { currentUser: { uid: 'owner' } } }))
vi.mock('@/lib/crypto/dek', () => ({ getCachedDEK: () => ({}) }))
vi.mock('@/lib/firestore/codec', () => ({ decodeChat: async (id: string, data: object) => ({ id, ...data }) }))
vi.mock('@/lib/api/chat', () => ({ streamChat: mocks.send }))
vi.mock('@/lib/data/conversation', () => ({
  checkOwner: vi.fn(), readHistory: mocks.history, conversationContext: mocks.context, saveMessage: mocks.save,
}))
vi.mock('@/lib/data/chats', () => ({
  getChat: async (id: string) => {
    const snap = await mocks.get()
    return snap.exists() ? { id, ...snap.data() } : null
  },
  takeFreshTextChat: mocks.fresh,
  updateChatTitle: mocks.title,
  streamMessages: (_id: string, callback: Function) => {
    callback(mocks.rows)
    return () => {}
  },
}))

afterEach(() => {
  cleanup()
  vi.clearAllMocks()
  mocks.id = 'c1'
  mocks.rows = [{ id: 'turn', role: 'user', text: 'Synced turn', createdAt: new Date() }]
})

describe('on-device transcript', () => {
  it('allows a hosted chat to submit with its resolved journal ID', async () => {
    mocks.get.mockResolvedValue({ exists: () => true, data: () => ({ userId: 'owner', kind: 'text', title: 'Hosted', journalId: 'j1' }) })
    HTMLElement.prototype.scrollIntoView = vi.fn()
    await act(async () => {
      render(<Suspense fallback={null}><ChatConversationPage /></Suspense>)
    })
    mocks.history.mockResolvedValue(mocks.rows)
    mocks.context.mockResolvedValue({ focalEntry: 'Linked entry', bio: 'Violinist' })
    mocks.send.mockImplementation(async (_id, _text, _journal, opts) => opts.onDelta('Answer'))
    const box = screen.getByRole('textbox') as HTMLTextAreaElement
    expect(box.disabled).toBe(false)
    fireEvent.change(box, { target: { value: 'Hosted turn' } })
    await act(async () => { fireEvent.keyDown(box, { key: 'Enter' }) })
    expect(mocks.context).toHaveBeenCalledWith(expect.any(Object), expect.any(Object), 'Hosted turn', mocks.rows)
    expect(mocks.send).toHaveBeenCalledWith('c1', 'Hosted turn', 'j1', expect.objectContaining({
      messageId: expect.any(String), history: [{ role: 'user', content: 'Synced turn' }], context: { focalEntry: 'Linked entry', bio: 'Violinist' },
    }))
  })

  it('saves one generated assistant opening with context only for a newly created chat', async () => {
    mocks.id = 'new'
    mocks.rows = []
    mocks.fresh.mockReturnValueOnce(true)
    mocks.history.mockResolvedValue([])
    mocks.context.mockResolvedValue({ memoryContext: 'Piano matters', recentThreads: 'A recital' })
    mocks.get.mockResolvedValue({ exists: () => true, data: () => ({ userId: 'owner', kind: 'text', title: 'New chat' }) })
    mocks.send.mockImplementation(async (_id, _text, _journal, opts) => opts.onDelta('How did your recital feel?'))
    HTMLElement.prototype.scrollIntoView = vi.fn()
    await act(async () => {
      render(<Suspense fallback={null}><ChatConversationPage /></Suspense>)
    })
    expect(mocks.send).toHaveBeenCalledWith('new', undefined, undefined, expect.objectContaining({
      history: [], context: { memoryContext: 'Piano matters', recentThreads: 'A recital' },
    }))
    expect(mocks.save).toHaveBeenCalledExactlyOnceWith(expect.any(Object), expect.any(Object), 'opening', 'assistant', 'How did your recital feel?')
    expect(mocks.title).not.toHaveBeenCalled()
    cleanup()
    await act(async () => {
      render(<Suspense fallback={null}><ChatConversationPage /></Suspense>)
    })
    expect(mocks.send).toHaveBeenCalledTimes(1)
  })

  it('blocks keyboard submission before metadata arrives and shows the synced transcript read-only', async () => {
    let resolve!: (snapshot: object) => void
    mocks.get.mockReturnValue(new Promise(r => { resolve = r }))
    HTMLElement.prototype.scrollIntoView = vi.fn()
    await act(async () => {
      render(<Suspense fallback={null}><ChatConversationPage /></Suspense>)
    })
    const box = screen.getByRole('textbox') as HTMLTextAreaElement
    expect(box.disabled).toBe(true)
    fireEvent.change(box, { target: { value: 'Do not send' } })
    fireEvent.keyDown(box, { key: 'Enter' })
    await act(async () => {
      resolve({ exists: () => true, data: () => ({ userId: 'owner', kind: 'text', title: 'Local', localModelID: '' }) })
    })
    expect(screen.getByText('Synced turn')).toBeTruthy()
    expect(screen.getByText(/continue this on-device conversation/i)).toBeTruthy()
    expect(screen.queryByRole('textbox')).toBeNull()
    expect(screen.queryByRole('button', { name: 'Send' })).toBeNull()
    expect(mocks.send).not.toHaveBeenCalled()
    expect(mocks.title).not.toHaveBeenCalled()
  })
})
