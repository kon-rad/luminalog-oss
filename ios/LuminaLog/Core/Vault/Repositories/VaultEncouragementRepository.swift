import Foundation

/// `EncouragementRepository` on a vault account. A message is the record
/// `report:encouragement:<date>_<slot>`; the inputs of a day are the record
/// `report:mirror-inputs:<date>`.
///
/// A day has one message per time-of-day slot, so everything asked by day or by
/// ID is three catalog lookups at most and never lists anything. Only the
/// delivered history needs to know which days exist, and asks `VaultIdIndex`.
@MainActor
final class VaultEncouragementRepository: EncouragementRepository {

    private static let spec = VaultDocumentSpec.encouragement
    private static let inputsSpec = VaultDocumentSpec.mirrorInputs
    private static let slots: [TimeOfDay] = [.morning, .afternoon, .evening]
    /// Messages resolved per step of the delivered history. Whole days are never split.
    private static let historyStep = 30

    let session: VaultSession
    private let index: VaultIdIndex

    /// `index` lists the `report` type and is shared with `VaultDailyReportRepository`.
    init(session: VaultSession, index: VaultIdIndex) {
        self.session = session
        self.index = index
    }

    private func decode(_ record: VaultJSONObject, id: String, cipher: FieldCipher) -> EncouragementMessage? {
        guard record["kind"]?.stringValue == Self.spec.kind else { return nil }
        return session.decode(record) {
            try? EncouragementMessage(
                firestore: VaultDocumentMapping.document(Self.spec, record: record), id: id, cipher: cipher)
        }
    }

    private func load(_ ids: [String]) async throws -> [EncouragementMessage] {
        guard !ids.isEmpty else { return [] }
        let key = try session.key()
        let records = try await session.records(ids: ids.map(Self.spec.recordId))
        let cipher = key.fieldCipher
        return try ids.compactMap { id in
            guard let record = records[Self.spec.recordId(id)] else { return nil }
            // An unreadable batch is not an invitation to regenerate it.
            guard let message = decode(record, id: id, cipher: cipher) else {
                throw VaultError.integrity("Unreadable encouragement")
            }
            return message
        }
    }

    private func dayIds(_ dateKey: String) -> [String] {
        Self.slots.map { EncouragementIds.documentId(dateKey: dateKey, timeOfDay: $0) }
    }

    func hasBatch(forDateKey dateKey: String) async throws -> Bool {
        !(try await session.records(ids: dayIds(dateKey).map(Self.spec.recordId))).isEmpty
    }

    func save(_ messages: [EncouragementMessage], inputs: MirrorInputs?) async throws {
        let cipher = try session.key().fieldCipher
        var drafts = try messages.map {
            try VaultDocumentMapping.record(Self.spec, documentId: $0.id, data: try $0.firestoreData(cipher: cipher))
        }
        if let inputs {
            drafts.append(try VaultDocumentMapping.record(
                Self.inputsSpec, documentId: inputs.dateKey, data: try inputs.firestoreData(cipher: cipher)))
        }
        guard !drafts.isEmpty else { return }
        // One operation, so a batch never exists without its inputs.
        try await session.stage(drafts.map(VaultDocumentMapping.replace))
        for draft in drafts {
            if let id = draft.json["id"]?.stringValue { index.insert(id) }
        }
    }

    func message(id: String) async throws -> EncouragementMessage? {
        try await load([id]).first
    }

    func inputs(forDateKey dateKey: String) async throws -> MirrorInputs? {
        guard let key = try? session.key(),
              let record = try await session.record(id: Self.inputsSpec.recordId(dateKey)),
              record["kind"]?.stringValue == Self.inputsSpec.kind else { return nil }
        return try? MirrorInputs(
            firestore: VaultDocumentMapping.document(Self.inputsSpec, record: record), dateKey: dateKey,
            cipher: key.fieldCipher)
    }

    func messages(forDateKey dateKey: String) async throws -> [EncouragementMessage] {
        try await load(dayIds(dateKey))
    }

    private var deliveries: [String: (ms: Int, task: Task<Void, Error>)] = [:]

    func markDelivered(id: String, at date: Date) async throws {
        let ms = VaultRecordMapping.ms(date)
        if let current = deliveries[id], current.ms == ms { return try await current.task.value }
        let previous = deliveries[id]?.task
        let task = Task {
            _ = await previous?.result
            try await self.persistDelivery(id: id, at: date)
        }
        deliveries[id] = (ms, task)
        defer { if deliveries[id]?.task == task { deliveries[id] = nil } }
        try await task.value
    }

    private func persistDelivery(id: String, at date: Date) async throws {
        let recordId = Self.spec.recordId(id)
        guard let record = try await session.record(id: recordId), record["kind"]?.stringValue == Self.spec.kind else {
            throw VaultError.missingObject(key: recordId)
        }
        let ms = VaultRecordMapping.ms(date)
        // Re-arming the same notification must not create another vault revision.
        if record["meta"]?.objectValue?["deliveredAtMs"]?.safeInt == ms { return }
        var patch = VaultRecordPatch()
        patch.meta["deliveredAtMs"] = .int(ms)
        patch.set["updatedAtMs"] = .int(ms)
        try await session.stagePatch(record, itemType: Self.spec.type, patch: patch, onDivergence: .overwrite)
    }

    func recentDelivered(limit: Int, before now: Date, after lastDeliveredAt: Date?) async throws -> [EncouragementMessage] {
        // Message IDs start with the day, so the days are walked from the newest
        // one that can hold a match, and only as many as the page needs are opened.
        let newest = Self.dateKey((lastDeliveredAt ?? now).addingTimeInterval(2 * 86_400))
        let ids = try await index.ids().compactMap {
            $0.hasPrefix(VaultRecordIds.encouragementPrefix) ? Self.spec.documentId($0) : nil
        }.filter { !VaultState.codeUnitLess(newest, EncouragementIds.dateKeyPrefix($0)) }
            .sorted { VaultState.codeUnitLess($1, $0) }
        var found: [(message: EncouragementMessage, at: Date)] = []
        var next = 0
        while next < ids.count, found.count < limit {
            var step: [String] = []
            while next < ids.count, step.count < Self.historyStep
                    || EncouragementIds.dateKeyPrefix(ids[next]) == EncouragementIds.dateKeyPrefix(step[step.count - 1]) {
                step.append(ids[next])
                next += 1
            }
            for message in try await load(step) {
                guard let at = message.deliveredAt, at <= now else { continue }
                if let lastDeliveredAt, at >= lastDeliveredAt { continue }
                found.append((message, at))
            }
        }
        return found.sorted { $0.at > $1.at }.prefix(limit).map(\.message)
    }

    private static func dateKey(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
