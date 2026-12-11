import { randomUUID } from 'node:crypto'
import type { Firestore } from 'firebase-admin/firestore'

/** Long operations that write outside Firestore need a persistent drain record.
 * Never expire a lease by time: an upload or provider call can outlive it. A
 * crash leaves a lease and deletion must fail closed until an operator proves
 * the operation cannot write and removes the orphan. */
export async function withAccountOperation<T>(
  db: Firestore, uid: string, kind: string, work: () => Promise<T>,
): Promise<T> {
  const marker = db.collection('accountDeletionMarkers').doc(uid)
  const operation = db.collection('accountOperationLeases').doc(uid).collection('operations').doc(randomUUID())
  await db.runTransaction(async tx => {
    if ((await tx.get(marker)).exists) throw new Error('Account deletion in progress')
    tx.create(operation, { kind, startedAtMs: Date.now() })
  })
  // A failed external operation may still commit remotely after a timeout, so
  // release only after a confirmed success. Failure deliberately blocks deletion.
  const result = await work()
  await operation.delete()
  return result
}
