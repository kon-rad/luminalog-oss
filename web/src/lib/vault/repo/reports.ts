// Daily reports, Mirror encouragements and their input snapshots on a vault
// account. The web app only reads them (the iOS app writes them), so this
// module has no write path.

import { isGeneric, type GenericRecord, type VaultRecord } from '@argo/vault'
import { compareIds } from './order'
import { dailyReportId, encouragementId, mirrorInputsId, openGenericSafe } from './recordCodec'
import type { VaultSession } from './session'

export interface VaultReport {
  id: string
  kind: string
  /** Decrypted fields; '' for one that could not be opened. */
  fields: Record<string, string>
  meta: Record<string, unknown>
}

function decodeReport(session: VaultSession, report: GenericRecord): Promise<VaultReport> {
  return session.decode(report, async () => ({
    id: report.id,
    kind: report.kind ?? '',
    fields: await openGenericSafe(session.dek(), report),
    meta: report.meta ?? {},
  }))
}

async function read(session: VaultSession, id: string): Promise<VaultReport | null> {
  const record = await session.reader.get(id)
  if (!record || !isGeneric(record as VaultRecord) || record.t !== 'report') return null
  return decodeReport(session, record as GenericRecord)
}

/**
 * When a daily report was generated, from its ID. The iOS app and the migrator
 * name a report `report:daily:<date>_<millis>` (the Firestore document ID). An
 * ID that is the date alone has no generation time and sorts as the oldest.
 */
function dailyReportGeneratedAt(id: string, date: string): number | null {
  const prefix = dailyReportId(date)
  if (id === prefix) return 0
  if (!id.startsWith(`${prefix}_`)) return null
  const suffix = id.slice(prefix.length + 1)
  return /^\d{1,16}$/.test(suffix) ? Number(suffix) : 0
}

/**
 * The newest daily report of one calendar day (`YYYY-MM-DD`): insights,
 * findings, question, emotionSummary.
 *
 * A day can hold several reports, each with its generation time in the ID, so
 * the ID cannot be built from the date. The catalog lists only entries and
 * conversations and looks items up by exact ID, so the candidates come from the
 * record index of the vault head the sync engine already holds (the same source
 * as memories). Only the one chosen record is decrypted.
 */
export async function getDailyReport(session: VaultSession, date: string): Promise<VaultReport | null> {
  let best: { record: GenericRecord; at: number } | null = null
  for (const record of await session.reader.listType('report')) {
    if (!isGeneric(record as VaultRecord)) continue
    const report = record as GenericRecord
    if (report.kind !== undefined && report.kind !== 'daily') continue
    const at = dailyReportGeneratedAt(report.id, date)
    if (at === null) continue
    if (!best || at > best.at || (at === best.at && compareIds(report.id, best.record.id) > 0)) best = { record: report, at }
  }
  return best ? decodeReport(session, best.record) : null
}

/** One Mirror encouragement by its ID (`<date>_<slot>`): field `text`. */
export function getEncouragement(session: VaultSession, id: string): Promise<VaultReport | null> {
  return read(session, encouragementId(id))
}

/** The inputs a day's encouragements were written from: fields `sources`, `system`, `user`. */
export function getMirrorInputs(session: VaultSession, dateKey: string): Promise<VaultReport | null> {
  return read(session, mirrorInputsId(dateKey))
}
