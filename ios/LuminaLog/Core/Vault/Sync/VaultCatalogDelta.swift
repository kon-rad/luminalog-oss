import Foundation

// From vault records to catalog rows, and from a stored object to its records.
//
// The catalog holds types, dates and object keys only. A row is derived from
// the record alone, so any unlocked client can rebuild the row of any revision
// from the vault, including for a revision another device wrote. The rules are
// the ones the web client applies, so both produce the same row.

enum VaultCatalogDelta {

    private static func ms(_ value: Int?) -> Int {
        guard let value, value >= 0 else { return 0 }
        return value
    }

    /// The catalog row of one record stored in `segmentKey`.
    static func row(for record: VaultRecord, segmentKey: String) -> VaultDeltaRow {
        if record.isTombstone {
            let at = ms(record.deletedAtMs)
            return VaultDeltaRow(
                itemId: record.id, itemType: record.itemType, createdAtMs: at, updatedAtMs: at, deleted: true,
                segmentKey: segmentKey)
        }
        var seen = Set<String>()
        let refs = VaultState.mediaRefs(of: record).map(\.ref).filter { seen.insert($0).inserted }
        switch record.type {
        case VaultRecordType.entry:
            var flags = VaultJSONObject()
            if let thumbnail = record.attachments.compactMap(\.thumbnailRef).first { flags["thumbnailRef"] = .string(thumbnail) }
            return VaultDeltaRow(
                itemId: record.id, itemType: VaultRecordType.entry, entryType: record.entryType,
                createdAtMs: ms(record.createdAtMs), updatedAtMs: ms(record.updatedAtMs), deleted: false,
                segmentKey: segmentKey, refs: refs, flags: flags)
        case VaultRecordType.conversation:
            var flags = VaultJSONObject()
            // The server refuses hosted model calls for a conversation kept on a local model.
            if let local = record.json["localModelId"], !local.isNull { flags["localModel"] = true }
            return VaultDeltaRow(
                itemId: record.id, itemType: VaultRecordType.conversation, createdAtMs: ms(record.createdAtMs),
                updatedAtMs: ms(record.updatedAtMs), deleted: false, segmentKey: segmentKey, refs: refs, flags: flags)
        case VaultRecordType.messages:
            let times = record.messages.map(\.atMs)
            return VaultDeltaRow(
                itemId: record.id, itemType: VaultRecordType.messages, parentId: record.conversationId,
                createdAtMs: ms(times.min()), updatedAtMs: ms(times.max()), deleted: false,
                segmentKey: segmentKey, refs: refs)
        default:
            return VaultDeltaRow(
                itemId: record.id, itemType: record.type, parentId: record.conversationId,
                createdAtMs: ms(record.createdAtMs), updatedAtMs: ms(record.updatedAtMs), deleted: false,
                segmentKey: segmentKey, refs: refs)
        }
    }

    /// Open a segment or a checkpoint named by a catalog row and return its
    /// records. The object is authenticated by its GCM tag, whose associated data
    /// names the vault and (for a segment) the object key, so an object swapped in
    /// storage does not open. When the caller knows the hash an authenticated
    /// manifest recorded, it passes `expectedSha256` and a mismatch is refused.
    static func openRecordObject(
        key: VaultKey, vaultId: String, objectKey: String, bytes: Data, expectedSha256: String? = nil
    ) throws -> [VaultRecord] {
        let sha256 = expectedSha256 ?? VaultHash.sha256Hex(bytes)
        if objectKey.hasPrefix("vault/items/") {
            let parts = objectKey.components(separatedBy: "/")
            guard parts.count == 5, parts[4] == VaultHash.sha256Hex(bytes) else {
                throw VaultError.integrity("Item file changed")
            }
            let envelope = try VaultEnvelope.fieldFromObjectBytes(bytes, what: "Item")
            let text = try key.openEnvelope(envelope, aad: "item|\(vaultId)|\(parts[2])|\(parts[3])")
            let record = try VaultRecord(validating: VaultJSON.parse(text))
            guard VaultHash.sha256Hex(Data(record.id.utf8)) == parts[2], String(record.rev) == parts[3] else {
                throw VaultError.integrity("Item version mismatch")
            }
            return [record]
        }
        if objectKey.hasPrefix(VaultFormat.segmentPrefix) {
            return try VaultCodec.openSegment(
                key: key, bytes: bytes, vaultId: vaultId,
                entry: VaultManifestSegment(
                    key: objectKey, sha256: sha256, bytes: bytes.count, firstRevision: 1,
                    lastRevision: VaultFormat.maxRevision))
        }
        if objectKey.hasPrefix(VaultFormat.checkpointPrefix) {
            guard let revision = VaultFormat.revision(ofCheckpointKey: objectKey) else {
                throw VaultError.format("Not a checkpoint key: \(objectKey)")
            }
            return try VaultCodec.openCheckpoint(
                key: key, bytes: bytes, vaultId: vaultId,
                entry: VaultManifestCheckpoint(revision: revision, key: objectKey, sha256: sha256)).records
        }
        throw VaultError.format("Object \(objectKey) does not hold records")
    }
}
