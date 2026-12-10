import { describe, expect, it, vi } from 'vitest'
import { deleteFirebaseIdentity } from './authAdapter'

describe('delete Firebase identity', () => {
  it('deletes only the specified UID', async () => {
    const auth = { deleteUser: vi.fn().mockResolvedValue(undefined) }
    await deleteFirebaseIdentity(auth, 'synthetic-owner')
    expect(auth.deleteUser).toHaveBeenCalledWith('synthetic-owner')
  })
  it('accepts an already-absent identity and retries other errors', async () => {
    const auth = { deleteUser: vi.fn().mockRejectedValueOnce({ code: 'auth/user-not-found' }).mockRejectedValueOnce({ code: 'auth/internal-error' }) }
    await expect(deleteFirebaseIdentity(auth, 'synthetic-owner')).resolves.toBeUndefined()
    await expect(deleteFirebaseIdentity(auth, 'synthetic-owner')).rejects.toEqual({ code: 'auth/internal-error' })
  })
  it('rejects malformed UIDs before calling Firebase', async () => {
    const auth = { deleteUser: vi.fn() }
    await expect(deleteFirebaseIdentity(auth, 'x/y')).rejects.toThrow('Invalid account UID')
    expect(auth.deleteUser).not.toHaveBeenCalled()
  })
})
