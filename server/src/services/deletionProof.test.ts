import { describe, expect, it } from 'vitest'
import { issueDeletionProof, consumeDeletionProof } from './deletionProof'

describe('account deletion proof', () => {
  it('is scoped to the authenticated uid and can be used once', () => {
    const proof = issueDeletionProof('alice', 1000)
    expect(consumeDeletionProof('bob', proof, 1001)).toBe(false)
    expect(consumeDeletionProof('alice', proof, 1001)).toBe(true)
    expect(consumeDeletionProof('alice', proof, 1001)).toBe(false)
  })
  it('expires and rejects malformed input', () => {
    const proof = issueDeletionProof('alice', 1000)
    expect(consumeDeletionProof('alice', proof, 301000)).toBe(false)
    expect(consumeDeletionProof('alice', 'invalid', 1000)).toBe(false)
  })
})
