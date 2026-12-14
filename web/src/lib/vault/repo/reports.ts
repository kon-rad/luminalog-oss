// Daily reports, Mirror encouragements and their input snapshots on a vault
// account. The web app only reads them (the iOS app writes them), so this
// module has no write path.

import { isGeneric, type GenericRecord, type VaultRecord } from '@argo/vault'
import { dailyReportId, encouragementId, mirrorInputsId, openGenericSafe } from './recordCodec'
import type { VaultSession } from './session'

export interface VaultReport {
  id: string
  kind: string
  /** Decrypted fields; '' for one that could not be opened. */
  fields: Record<string, string>
  meta: Record<string, unknown>
}

async function read(session: VaultSession, id: string): Promise<VaultReport | null> {
  const record = await session.reader.get(id)
  if (!record || !isGeneric(record as VaultRecord) || record.t !== 'report') return null
  const report = record as GenericRecord
  return session.decode(report, async () => ({
    id: report.id,
    kind: report.kind ?? '',
    fields: await openGenericSafe(session.dek(), report),
    meta: report.meta ?? {},
  }))
}

/** The daily report of one calendar day (`YYYY-MM-DD`): insights, findings, question, emotionSummary. */
export function getDailyReport(session: VaultSession, date: string): Promise<VaultReport | null> {
  return read(session, dailyReportId(date))
}

/** One Mirror encouragement by its ID (`<date>_<slot>`): field `text`. */
export function getEncouragement(session: VaultSession, id: string): Promise<VaultReport | null> {
  return read(session, encouragementId(id))
}

/** The inputs a day's encouragements were written from: fields `sources`, `system`, `user`. */
export function getMirrorInputs(session: VaultSession, dateKey: string): Promise<VaultReport | null> {
  return read(session, mirrorInputsId(dateKey))
}
