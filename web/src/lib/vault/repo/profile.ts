// The personal part of the profile on a vault account.
//
// `users/{uid}` stays in Firestore for identity, counters, billing and consent.
// What moved into the vault is the personal text: the biography and profile
// details (record `profile`) and the timezone, summary settings and daily
// prompt (record `preferences`). This module reads those two records and lays
// them over a profile decoded from Firestore, so the app sees one profile.

import { isGeneric, type GenericRecord, type VaultRecord } from '@argo/vault'
import type { UserProfile } from '@/lib/firestore/models'
import { liveQuery } from './live'
import { PREFERENCES_ID, PROFILE_ID, openSafe } from './recordCodec'
import type { VaultSession } from './session'

export interface VaultPersonalProfile {
  biography?: string
  timezone?: string
  summaryConfig?: unknown
  /** `{ <key>: envelope }`, the shape `users/{uid}.profileDetails` has in Firestore. */
  profileDetails?: Record<string, unknown>
  /** `{ text: envelope, prompts: [{ text: envelope }] }`, the Firestore shape. */
  dailyPrompt?: Record<string, unknown>
}

const DETAIL_PREFIX = 'profileDetails.'

function generic(record: unknown, type: string): GenericRecord | null {
  return record && isGeneric(record as VaultRecord) && (record as GenericRecord).t === type
    ? (record as GenericRecord)
    : null
}

/** The personal profile fields the vault holds. Empty when the records do not exist yet. */
export async function getPersonalProfile(session: VaultSession): Promise<VaultPersonalProfile> {
  const records = await session.reader.getMany([PROFILE_ID, PREFERENCES_ID])
  const profile = generic(records.get(PROFILE_ID), 'profile')
  const preferences = generic(records.get(PREFERENCES_ID), 'preferences')
  const out: VaultPersonalProfile = {}
  if (profile) {
    if (profile.fields.biography) out.biography = await openSafe(session.dek(), profile.fields.biography)
    const details: Record<string, unknown> = {}
    for (const [name, field] of Object.entries(profile.fields)) {
      if (name.startsWith(DETAIL_PREFIX)) details[name.slice(DETAIL_PREFIX.length)] = field.env
    }
    if (Object.keys(details).length > 0) out.profileDetails = details
  }
  if (preferences) {
    const meta = preferences.meta ?? {}
    if (typeof meta.timezone === 'string' && meta.timezone) out.timezone = meta.timezone
    if (meta.summaryConfig !== undefined && meta.summaryConfig !== null) out.summaryConfig = meta.summaryConfig
    const prompt: Record<string, unknown> = {
      ...(meta.dailyPrompt && typeof meta.dailyPrompt === 'object' ? (meta.dailyPrompt as Record<string, unknown>) : {}),
    }
    if (preferences.fields['dailyPrompt.text']) prompt.text = preferences.fields['dailyPrompt.text'].env
    const prompts = preferences.lists?.['dailyPrompt.prompts']
    if (prompts && prompts.length > 0) prompt.prompts = prompts.map((p) => ({ text: p.env }))
    if (Object.keys(prompt).length > 0) out.dailyPrompt = prompt
  }
  return out
}

/** A profile decoded from `users/{uid}` with the vault's personal fields laid over it. */
export function mergeProfile(base: UserProfile, personal: VaultPersonalProfile): UserProfile {
  const merged: UserProfile = { ...base }
  if (personal.biography !== undefined) merged.biography = personal.biography
  if (personal.timezone !== undefined) merged.timezone = personal.timezone
  if (personal.summaryConfig !== undefined) merged.summaryConfig = personal.summaryConfig
  if (personal.profileDetails !== undefined) merged.profileDetails = personal.profileDetails
  if (personal.dailyPrompt !== undefined) merged.dailyPrompt = personal.dailyPrompt
  return merged
}

/** Live personal profile fields: now, and after every change to the two records. */
export function streamPersonalProfile(
  session: VaultSession,
  onData: (personal: VaultPersonalProfile) => void,
  onError?: (e: unknown) => void,
): () => void {
  return liveQuery(session, () => getPersonalProfile(session), onData, onError, (ids) =>
    ids.some((id) => id === PROFILE_ID || id === PREFERENCES_ID),
  )
}
