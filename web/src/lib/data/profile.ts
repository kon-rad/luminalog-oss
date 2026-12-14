// The user profile, whichever store the account is on. Same names, parameters
// and results as `lib/firestore/profile.ts`.
//
// `users/{uid}` stays in Firestore on both backends: it holds identity,
// counters, billing and consent, and it is not fenced. So seeding and the
// stats transactions always go to the Firestore module. What differs for a
// vault account is where the personal text is read from: the biography,
// profile details, timezone, summary settings and daily prompt come from the
// vault and are laid over the profile decoded from Firestore.

import * as firestoreProfile from '@/lib/firestore/profile'
import type { UserProfile } from '@/lib/firestore/models'
import * as vaultProfile from '@/lib/vault/repo/profile'
import { backendResolver } from './runtime'

export const buildUserSeed = firestoreProfile.buildUserSeed

/** Seed `users/{uid}` on first sign-in. Identity data: Firestore on both backends. */
export const ensureUserDocument = (): Promise<boolean> => firestoreProfile.ensureUserDocument()

/** Advance goal and streak counters after a save. Counters stay in `users/{uid}` on both backends. */
export const recordEntrySaved = (wordCountDelta: number, entryDate: Date): Promise<void> =>
  firestoreProfile.recordEntrySaved(wordCountDelta, entryDate)

/** Count one answered prompt. Counters stay in `users/{uid}` on both backends. */
export const recordPromptAnswered = (): Promise<void> => firestoreProfile.recordPromptAnswered()

export const streamProfile = (uid: string, onData: (p: UserProfile | null) => void): (() => void) => {
  const resolver = backendResolver()
  // Known Firestore account: the untouched Firestore stream.
  if (resolver.peek()?.kind === 'firestore') return firestoreProfile.streamProfile(uid, onData)

  let stopped = false
  let base: UserProfile | null | undefined
  let personal: vaultProfile.VaultPersonalProfile | null = null
  let overlay = false
  let unsubscribeVault: (() => void) | null = null
  const emit = () => {
    if (stopped || base === undefined) return
    if (base === null) onData(null)
    // On a vault account the personal text must come from the vault. Until it
    // has been read, the profile is withheld instead of showing a frozen copy.
    else if (!overlay) onData(base)
    else if (personal) onData(vaultProfile.mergeProfile(base, personal))
  }
  let decided = false
  const unsubscribeFirestore = firestoreProfile.streamProfile(uid, (profile) => {
    base = profile
    if (decided) emit()
  })
  void (async () => {
    try {
      const state = await resolver.resolve()
      if (stopped) return
      if (state.kind === 'vault') {
        overlay = true
        const session = await resolver.session(state)
        if (stopped) return
        unsubscribeVault = vaultProfile.streamPersonalProfile(session, (next) => {
          personal = next
          emit()
        })
      } else if (state.kind === 'unavailable') {
        // Identity and counters are still readable; the personal text is not.
        overlay = true
        personal = { biography: '' }
      }
    } catch (err) {
      console.warn('[profile] backend lookup failed:', String(err))
    } finally {
      decided = true
      emit()
    }
  })()
  return () => {
    stopped = true
    unsubscribeFirestore()
    unsubscribeVault?.()
  }
}
