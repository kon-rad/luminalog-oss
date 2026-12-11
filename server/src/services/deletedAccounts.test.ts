import { describe, expect, it } from 'vitest'
import { isAccountDeleted, markAccountDeleted } from './deletedAccounts'

describe('deleted accounts guard', () => {
  it('rejects a deleted uid for an hour, then forgets it', () => {
    markAccountDeleted('gone', 1000)
    expect(isAccountDeleted('gone', 2000)).toBe(true)
    expect(isAccountDeleted('other', 2000)).toBe(false)
    expect(isAccountDeleted('gone', 1000 + 60 * 60 * 1000)).toBe(false)
  })
})
