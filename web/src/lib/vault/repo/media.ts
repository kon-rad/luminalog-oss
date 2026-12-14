// Media of a vault account. An attachment names a stored object by a
// root-relative reference; the object is an LLM1 container sealed with the
// data key. Thumbnails of a visible page are fetched together; an original is
// fetched only when the user opens it. Decrypted bytes are handed to the
// caller and not kept here.

import { MissingObjectError, decryptLLM1, isValidRef } from '@argo/vault'
import type { VaultSession } from './session'

function check(ref: string): void {
  if (!isValidRef(ref)) throw new Error(`media: ${ref} is not a valid vault reference`)
}

/** Download and decrypt one original, on demand. */
export async function fetchMedia(session: VaultSession, ref: string): Promise<Uint8Array> {
  check(ref)
  const stored = await session.store.get(ref)
  if (!stored) throw new MissingObjectError(ref)
  return decryptLLM1(session.dek(), stored.bytes)
}

/** Download and decrypt the thumbnails of a visible page in one batch. Missing or unreadable ones are left out. */
export async function fetchThumbnails(session: VaultSession, refs: string[]): Promise<Map<string, Uint8Array>> {
  const unique = [...new Set(refs)]
  unique.forEach(check)
  const { store } = session
  const objects = store.getMany ? await store.getMany(unique) : await Promise.all(unique.map((r) => store.get(r)))
  const dek = session.dek()
  const out = new Map<string, Uint8Array>()
  for (let i = 0; i < unique.length; i++) {
    const object = objects[i]
    if (!object) continue
    try {
      out.set(unique[i]!, await decryptLLM1(dek, object.bytes))
    } catch {
      // An unreadable thumbnail is shown as missing; the entry still lists.
    }
  }
  return out
}
