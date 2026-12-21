import type { DocumentData } from 'firebase/firestore'
import { openField, openFieldSafe } from '@/lib/crypto/envelope'
import { factMetadata, type ProfileFact } from '@/lib/ai/aboutMe'

export async function decodeProfileFact(key: CryptoKey, id: string, data: DocumentData): Promise<ProfileFact> {
  const userAuthored = data.userAuthored === true
  const importance = data.meta ? JSON.parse(await openField(key, data.meta, 'userFacts.meta')).importance : userAuthored ? 8 : 5
  return {
    id, userAuthored, importance: typeof importance === 'number' ? importance : null,
    statement: await openField(key, data.statement, 'userFacts.statement'),
    subject: await openFieldSafe(key, data.subject, 'userFacts.subject'),
    ...factMetadata({
      category: data.category ? await openFieldSafe(key, data.category, 'userFacts.category') : '',
      evidence: data.evidence, supersededBy: data.supersededBy,
      updatedAtMs: data.updatedAt?.toMillis?.(), lastConfirmedAtMs: data.lastConfirmedAt?.toMillis?.(),
      validFromMs: data.validFrom?.toMillis?.(), validToMs: data.validTo?.toMillis?.(),
    }),
  }
}
