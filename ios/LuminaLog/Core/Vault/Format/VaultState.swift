import Foundation

/// A record the resolver did not accept. These indicate a faulty writer, not corruption.
struct VaultIgnoredRecord: Equatable {
    enum Reason: String {
        /// Its `rev` is lower than the record already held for the item.
        case stale
        /// The item is deleted and the record is not an explicit undelete.
        case tombstoned
    }

    let id: String
    let rev: Int
    let type: String
    let reason: Reason
}

/// Resolution (format spec, section 10): from an ordered stream of records to
/// the latest record per item.
///
/// Records are applied in order: the checkpoint first, then each listed segment
/// in manifest order, records in array order.
///   1. A record with a lower `rev` than the one held for its id is ignored.
///   2. Otherwise a later record supersedes the earlier one for the same id.
///   3. While the held record is a tombstone, only another tombstone, or a
///      record with a higher `rev` that carries `"undelete": true`, is accepted.
///      A deletion is never resurrected silently.
///   4. A record may not change the type of an existing item.
///   5. Records that name a `conversationId` (message batches, chunk maps) are
///      not live while that conversation is tombstoned.
struct VaultState: Equatable {

    /// Latest accepted record per item id, tombstones included.
    private(set) var latest: [String: VaultRecord] = [:]
    private(set) var ignored: [VaultIgnoredRecord] = []

    init() {}

    /// Why `record` would be refused on top of this state, or nil when it would be accepted.
    func refusalReason(for record: VaultRecord) -> VaultIgnoredRecord.Reason? {
        guard let held = latest[record.id] else { return nil }
        if record.rev < held.rev { return .stale }
        if held.isTombstone {
            if record.isTombstone { return nil }
            if record.undelete, record.rev > held.rev { return nil }
            return .tombstoned
        }
        return nil
    }

    mutating func apply(_ records: [VaultRecord]) throws {
        for record in records {
            if let reason = refusalReason(for: record) {
                ignored.append(VaultIgnoredRecord(id: record.id, rev: record.rev, type: record.type, reason: reason))
                continue
            }
            if let held = latest[record.id], held.itemType != record.itemType {
                throw VaultError.format("Record \(record.id): type changes from \(held.itemType) to \(record.itemType)")
            }
            latest[record.id] = record
        }
    }

    /// The record held for an id when the item is live.
    func liveRecord(id: String) -> VaultRecord? {
        guard let record = latest[id], isLive(record) else { return nil }
        return record
    }

    private func isLive(_ record: VaultRecord) -> Bool {
        if record.isTombstone { return false }
        if let parent = record.conversationId, let held = latest[parent], held.isTombstone { return false }
        return true
    }

    /// Live records: not tombstones, and not dependents of a tombstoned conversation. Sorted by id.
    var liveRecords: [VaultRecord] {
        latest.values.filter(isLive).sorted(by: Self.byId)
    }

    var tombstones: [VaultRecord] {
        latest.values.filter(\.isTombstone).sorted(by: Self.byId)
    }

    /// Every held record sorted by id: the content of a checkpoint.
    var checkpointRecords: [VaultRecord] {
        latest.values.sorted(by: Self.byId)
    }

    /// Live items per record type, plus `tombstone` for deleted items.
    var counts: [String: Int] {
        var out: [String: Int] = [:]
        for record in latest.values where isLive(record) { out[record.type, default: 0] += 1 }
        let dead = latest.values.filter(\.isTombstone).count
        if dead > 0 { out[VaultRecordType.tombstone] = dead }
        return out
    }

    /// Ordering by UTF-16 code units, the order the reference sorts strings in.
    static func codeUnitLess(_ a: String, _ b: String) -> Bool {
        a.utf16.lexicographicallyPrecedes(b.utf16)
    }

    private static func byId(_ a: VaultRecord, _ b: VaultRecord) -> Bool {
        codeUnitLess(a.id, b.id)
    }
}
