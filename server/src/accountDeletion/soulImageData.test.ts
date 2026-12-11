import { describe, expect, it, vi } from 'vitest'
import { deleteOwnedSoulImage } from './soulImageData'

function fixture(tokenId: unknown, references: string[]) {
  return { collection: () => ({
    doc: () => ({ get: async () => ({ data: () => ({ nft: { tokenId } }) }) }),
    where: () => ({ limit: () => ({ get: async () => ({ docs: references.map(id => ({ id })) }) }) }),
  }) } as any
}
describe('deleteOwnedSoulImage', () => {
  it('deletes the exact owned public image key', async () => {
    const remove = vi.fn(async () => {})
    await deleteOwnedSoulImage(fixture('42', ['alice']), 'alice', remove)
    expect(remove).toHaveBeenCalledWith('soul/42/hero.png')
  })
  it('does not remove images shared with another user', async () => {
    const remove = vi.fn(async () => {})
    await expect(deleteOwnedSoulImage(fixture('42', ['alice', 'bob']), 'alice', remove)).rejects.toThrow('another account')
    expect(remove).not.toHaveBeenCalled()
  })
  it('rejects malformed token identifiers and does not delete anything', async () => {
    const remove = vi.fn(async () => {})
    await expect(deleteOwnedSoulImage(fixture('../secret', ['alice']), 'alice', remove)).rejects.toThrow('Invalid soul token ID')
    expect(remove).not.toHaveBeenCalled()
  })
  it('does nothing when the user has no soul token', async () => {
    const remove = vi.fn(async () => {})
    await deleteOwnedSoulImage(fixture(undefined, []), 'alice', remove)
    expect(remove).not.toHaveBeenCalled()
  })
})
