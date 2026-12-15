import Foundation

/// `DailyReportRepository` on a vault account. A report is the record
/// `report:daily:<id>`, where `<id>` is the report's own ID (`<date>_<millis>`),
/// as the migrator writes it.
///
/// A report is read by ID through the catalog. Which reports exist is asked of
/// `VaultIdIndex`: the catalog cannot list reports, so the first listing on a
/// device reads the vault head once.
@MainActor
final class VaultDailyReportRepository: DailyReportRepository {

    private static let spec = VaultDocumentSpec.dailyReport

    let session: VaultSession
    private let index: VaultIdIndex

    /// `index` lists the `report` type and is shared with `VaultEncouragementRepository`.
    init(session: VaultSession, index: VaultIdIndex) {
        self.session = session
        self.index = index
    }

    /// Report IDs, newest first. IDs start with the date and then the generation time.
    private func reportIds() async throws -> [String] {
        try await index.ids().compactMap {
            $0.hasPrefix(VaultRecordIds.dailyReportPrefix) ? Self.spec.documentId($0) : nil
        }.sorted { VaultState.codeUnitLess($1, $0) }
    }

    private func load(_ ids: [String]) async throws -> [DailyInsightsReport] {
        guard !ids.isEmpty, let key = try? session.key() else { return [] }
        let records = try await session.records(ids: ids.map(Self.spec.recordId))
        let cipher = key.fieldCipher
        return ids.compactMap { id in
            guard let record = records[Self.spec.recordId(id)], record["kind"]?.stringValue == Self.spec.kind else { return nil }
            return session.decode(record) {
                try? DailyInsightsReport(
                    firestore: VaultDocumentMapping.document(Self.spec, record: record), id: id, cipher: cipher)
            }
        }
    }

    func report(for date: String) async throws -> DailyInsightsReport? {
        guard let latest = try await reportIds().first(where: { $0.hasPrefix(date + "_") }) else { return nil }
        return try await load([latest]).first
    }

    func recentReports(limit: Int, after lastId: String?) async throws -> [DailyInsightsReport] {
        var ids = try await reportIds()
        if let lastId { ids = ids.filter { VaultState.codeUnitLess($0, lastId) } }
        return try await load(Array(ids.prefix(limit)))
    }

    func save(_ report: DailyInsightsReport) async throws {
        let draft = try VaultDocumentMapping.record(
            Self.spec, documentId: report.id, data: try report.firestoreData(cipher: try session.key().fieldCipher))
        try await session.stage([VaultDocumentMapping.replace(draft)])
        index.insert(Self.spec.recordId(report.id))
    }

    func deleteReport(id: String) async throws {
        let recordId = Self.spec.recordId(id)
        try await session.stage([.delete(id: recordId, itemType: Self.spec.type, deletedAtMs: session.now())])
        index.remove([recordId])
    }
}
