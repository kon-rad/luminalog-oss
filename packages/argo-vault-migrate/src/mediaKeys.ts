// Which stored media keys the vault object URL route will sign.
//
// Existing media stays where it is: `users/<uid>/journals/<id>/<file>` and
// `users/<uid>/voice/<file>`. A vault record names it by a root-relative
// reference (the key without `users/<uid>/`). The route signs reads of a
// legacy key only when it has the conservative shape below, so a key outside
// that shape would be unreadable after the switch. The migrator finds those
// before the switch instead of after.
//
// The shapes are the ones in server/src/services/vault/objectUrls.ts. A test
// compares them with that file when it is present.

export const MAX_KEY_LENGTH = 512

export const LEGACY_JOURNAL_MEDIA = /^journals\/[A-Za-z0-9_-]{1,128}\/[A-Za-z0-9_-][A-Za-z0-9._-]{0,199}$/
export const LEGACY_VOICE = /^voice\/[A-Za-z0-9_-][A-Za-z0-9._-]{0,199}$/
export const VAULT_OBJECT = /^vault\/objects\/[0-9a-f]{2}\/[0-9a-f]{32}$/

export type MediaKeyVerdict =
  | { ok: true; ref: string }
  | { ok: false; reason: 'not_a_string' | 'outside_account' | 'shape_refused' }

/** Turn a stored S3 key into a vault reference, or say why the route would refuse it. */
export function mediaRefForKey(uid: string, key: unknown): MediaKeyVerdict {
  if (typeof key !== 'string' || key.length === 0) return { ok: false, reason: 'not_a_string' }
  const root = `users/${uid}/`
  if (!key.startsWith(root)) return { ok: false, reason: 'outside_account' }
  const ref = key.slice(root.length)
  if (ref.length === 0 || ref.length > MAX_KEY_LENGTH) return { ok: false, reason: 'shape_refused' }
  if (ref.startsWith('/') || ref.includes('\\') || ref.includes('%')) return { ok: false, reason: 'shape_refused' }
  if (ref.split('/').some((part) => part === '' || part === '.' || part === '..')) {
    return { ok: false, reason: 'shape_refused' }
  }
  if (LEGACY_JOURNAL_MEDIA.test(ref) || LEGACY_VOICE.test(ref) || VAULT_OBJECT.test(ref)) return { ok: true, ref }
  return { ok: false, reason: 'shape_refused' }
}
