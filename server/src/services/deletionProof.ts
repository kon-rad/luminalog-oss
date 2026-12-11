import { createHash, randomBytes } from 'node:crypto'

// Purpose-specific, one-use proof after verifying wallet ownership. Process-local:
// restart or routing to another worker invalidates it, so validation fails closed.
const TTL_MS = 5 * 60 * 1000
const MAX_PROOFS = 10_000
const proofs = new Map<string, { uid: string; expiresAt: number }>()
const hash = (proof: string) => createHash('sha256').update(proof).digest('hex')

export function issueDeletionProof(uid: string, now = Date.now()): string {
  for (const [key, value] of proofs) if (value.expiresAt <= now) proofs.delete(key)
  if (proofs.size >= MAX_PROOFS) throw new Error('Deletion proof capacity reached')
  const token = randomBytes(32).toString('hex')
  proofs.set(hash(token), { uid, expiresAt: now + TTL_MS })
  return token
}

export function consumeDeletionProof(uid: string, proof: unknown, now = Date.now()): boolean {
  if (typeof proof !== 'string' || !/^[0-9a-f]{64}$/.test(proof)) return false
  const key = hash(proof)
  const record = proofs.get(key)
  if (!record || record.uid !== uid || record.expiresAt <= now) return false
  proofs.delete(key)
  return true
}
