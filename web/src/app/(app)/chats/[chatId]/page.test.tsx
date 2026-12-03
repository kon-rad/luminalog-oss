/** @vitest-environment jsdom */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react'
import { Suspense } from 'react'
import ChatConversationPage from './page'

const mocks = vi.hoisted(() => ({ get: vi.fn(), send: vi.fn(), title: vi.fn() }))
vi.mock('next/navigation', () => ({ useRouter: () => ({ push: vi.fn() }) }))
vi.mock('firebase/firestore', () => ({ doc: vi.fn(), getDoc: mocks.get }))
vi.mock('@/lib/firebase', () => ({ db: {}, auth: { currentUser: { uid: 'owner' } } }))
vi.mock('@/lib/crypto/dek', () => ({ getCachedDEK: () => ({}) }))
vi.mock('@/lib/firestore/codec', () => ({ decodeChat: async (id: string, data: object) => ({ id, ...data }) }))
vi.mock('@/lib/api/chat', () => ({ streamChat: mocks.send }))
vi.mock('@/lib/firestore/chats', () => ({
  updateChatTitle: mocks.title,
  streamMessages: (_id: string, callback: Function) => {
    callback([{ id: 'turn', role: 'user', text: 'Synced turn', createdAt: new Date() }])
    return () => {}
  },
}))

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('on-device transcript', () => {
  it('allows a hosted chat to submit with its resolved journal ID', async () => {
    mocks.get.mockResolvedValue({ exists: () => true, data: () => ({ userId: 'owner', kind: 'text', title: 'Hosted', journalId: 'j1' }) })
    HTMLElement.prototype.scrollIntoView = vi.fn()
    await act(async () => {
      render(<Suspense fallback={null}><ChatConversationPage params={Promise.resolve({ chatId: 'c1' })} /></Suspense>)
    })
    const box = screen.getByRole('textbox') as HTMLTextAreaElement
    expect(box.disabled).toBe(false)
    fireEvent.change(box, { target: { value: 'Hosted turn' } })
    await act(async () => { fireEvent.keyDown(box, { key: 'Enter' }) })
    expect(mocks.send).toHaveBeenCalledWith('c1', 'Hosted turn', 'j1', expect.objectContaining({ messageId: expect.any(String) }))
  })

  it('blocks keyboard submission before metadata arrives and shows the synced transcript read-only', async () => {
    let resolve!: (snapshot: object) => void
    mocks.get.mockReturnValue(new Promise(r => { resolve = r }))
    HTMLElement.prototype.scrollIntoView = vi.fn()
    await act(async () => {
      render(<Suspense fallback={null}><ChatConversationPage params={Promise.resolve({ chatId: 'c1' })} /></Suspense>)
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
