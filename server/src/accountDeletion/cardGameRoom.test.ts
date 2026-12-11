import { describe, expect, it } from 'vitest'
import { scrubCardGameRoom } from './cardGameData'

describe('deleted account in shared card-game rooms', () => {
  it('removes only the deleted user host and player attribution', () => {
    const result = scrubCardGameRoom({ hostUid: 'alice', hostName: 'Alice', players: [
      { uid: 'alice', name: 'Alice' }, { uid: 'bob', name: 'Bob' }, { uid: null, name: 'Guest' },
    ] }, 'alice')
    expect(result).toEqual({ hostUid: null, hostName: 'Deleted user', players: [
      { uid: 'bob', name: 'Bob' }, { uid: null, name: 'Guest' },
    ] })
  })
  it('does not alter a room with no matching account', () => {
    expect(scrubCardGameRoom({ hostUid: 'bob', players: [{ uid: 'bob', name: 'Bob' }] }, 'alice')).toBeNull()
  })
})
