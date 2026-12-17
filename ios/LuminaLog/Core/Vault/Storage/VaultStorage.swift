import Foundation

/// A verified read of a vault: the header, the head it names and the resolved state.
struct VaultSnapshot: Equatable {
    let header: VaultHeader
    /// True when the vault declares a newer format version: reads work, commit refuses.
    let readOnly: Bool
    /// 0 for a vault with a header and no commit yet.
    let revision: Int
    let storageGeneration: Int
    let pointer: VaultPointer?
    /// The etag read with the pointer; the next commit replaces the pointer only if it still matches.
    let pointerEtag: String?
    let manifest: VaultManifest?
    let state: VaultState

    /// What a client stores after accepting this snapshot, to detect a rollback on the next read.
    var lastSeen: VaultLastSeen {
        VaultLastSeen(
            revision: revision,
            storageGeneration: pointer == nil ? nil : storageGeneration,
            manifestSha256: pointer?.manifestSha256)
    }
}

/// The newest state a client already accepted (format spec, section 12.2).
struct VaultLastSeen: Equatable, Codable {
    var revision: Int
    var storageGeneration: Int?
    /// When given and the revision is unchanged, the manifest hash must be unchanged too.
    var manifestSha256: String?

    init(revision: Int, storageGeneration: Int? = nil, manifestSha256: String? = nil) {
        self.revision = revision
        self.storageGeneration = storageGeneration
        self.manifestSha256 = manifestSha256
    }
}

struct VaultCommitInput {
    /// New and changed records. Commit assigns `rev`.
    var records: [VaultRecordDraft]
    /// Stable across retries of the same change.
    var operationId: String
    var deviceId: String
    var committedAtMs: Int
    /// Already encrypted media to store before the segment. Each key is written with `If-None-Match: *`.
    var objects: [(key: String, bytes: Data)] = []
    /// Force a checkpoint of the base state. Nil lets the size and age policy decide.
    var checkpoint: Bool?
    /// Only read for the first commit of a vault.
    var storageGeneration: Int = 1
}

/// Another writer replaced the pointer first. Nothing visible changed.
struct VaultCommitConflict: Equatable {
    /// 412 Precondition Failed, or 409 when a conflicting write was in flight.
    let httpStatus: Int
    let baseRevision: Int
    let attemptedRevision: Int
    /// Objects this attempt wrote that no pointer names. Safe to leave or collect later.
    let orphanedKeys: [String]
}

enum VaultCommitResult: Equatable {
    case committed(revision: Int, snapshot: VaultSnapshot)
    case conflict(VaultCommitConflict)
}

/// Reading and committing a vault through a `VaultObjectStore`.
enum VaultStorage {

    /// Write a checkpoint once this many revisions have passed since the last one.
    static let checkpointEveryRevisions = 200
    /// Or once the listed segments pass this many stored bytes.
    static let checkpointSegmentBytes = 8 * (1 << 20)

    // MARK: - Header

    static func readHeader(store: VaultObjectStore) async throws -> VaultHeader {
        guard let found = try await store.get(VaultFormat.headerKey) else {
            throw VaultError.missingObject(key: VaultFormat.headerKey)
        }
        return try VaultCodec.parseHeader(found.bytes)
    }

    /// Write the header of a new vault. Refuses when a header already exists.
    static func createVault(
        store: VaultObjectStore, key: VaultKey, vaultId: String = UUID().uuidString.lowercased(),
        createdAtMs: Int, keySlots: [String: WrappedKey]
    ) async throws -> VaultSnapshot {
        let header = try VaultCodec.buildHeader(key: key, vaultId: vaultId, createdAtMs: createdAtMs, keySlots: keySlots)
        try await store.put(VaultFormat.headerKey, bytes: header.encoded(), condition: .ifNoneMatch)
        return emptySnapshot(header)
    }

    private static func emptySnapshot(_ header: VaultHeader) -> VaultSnapshot {
        VaultSnapshot(
            header: header, readOnly: header.isReadOnly, revision: 0, storageGeneration: 0,
            pointer: nil, pointerEtag: nil, manifest: nil, state: VaultState())
    }

    // MARK: - Read

    private static func mustGet(_ store: VaultObjectStore, _ key: String) async throws -> Data {
        guard let found = try await store.get(key) else { throw VaultError.missingObject(key: key) }
        return found.bytes
    }

    /// Load the checkpoint and segments a manifest lists and resolve them.
    static func loadState(store: VaultObjectStore, key: VaultKey, manifest: VaultManifest) async throws -> VaultState {
        var state = VaultState()
        if let checkpoint = manifest.checkpoint {
            let bytes = try await mustGet(store, checkpoint.key)
            try state.apply(try VaultCodec.openCheckpoint(key: key, bytes: bytes, vaultId: manifest.vaultId, entry: checkpoint).records)
        }
        for entry in manifest.segments {
            let bytes = try await mustGet(store, entry.key)
            try state.apply(try VaultCodec.openSegment(key: key, bytes: bytes, vaultId: manifest.vaultId, entry: entry))
        }
        return state
    }

    private static func sameCounts(_ a: [String: Int], _ b: [String: Int]) -> Bool {
        Set(a.keys).union(b.keys).allSatisfy { (a[$0] ?? 0) == (b[$0] ?? 0) }
    }

    /// Read a vault: header, key check, pointer and seal, rollback check,
    /// manifest, checkpoint, listed segments, then the latest record per item.
    /// Every object is verified against the hash its authenticated parent names
    /// before it is trusted. Any mismatch fails the whole read.
    static func read(store: VaultObjectStore, key: VaultKey, lastSeen: VaultLastSeen? = nil) async throws -> VaultSnapshot {
        let header = try await readHeader(store: store)
        try VaultCodec.verifyKeyCheck(key: key, header: header)
        do {
            return try await readBody(store: store, key: key, header: header, lastSeen: lastSeen)
        } catch let error as VaultError where header.isReadOnly && error.isFormatOrIntegrity {
            // A newer format that this codec cannot follow is refused as a whole.
            throw VaultError.unsupportedFormatVersion(
                message: "Format version \(header.formatVersion) is not readable by this version: \(error.localizedDescription)",
                formatVersion: header.formatVersion)
        }
    }

    private static func readBody(
        store: VaultObjectStore, key: VaultKey, header: VaultHeader, lastSeen seen: VaultLastSeen?
    ) async throws -> VaultSnapshot {
        guard let stored = try await store.get(VaultFormat.pointerKey) else {
            if let seen, seen.revision > 0 {
                throw VaultError.rollback(
                    message: "The pointer is gone but a committed revision was seen before",
                    seenRevision: seen.revision, foundRevision: 0)
            }
            return emptySnapshot(header)
        }
        let pointer = try VaultCodec.openPointer(key: key, bytes: stored.bytes, header: header)
        if let seen {
            if let generation = seen.storageGeneration, pointer.storageGeneration < generation {
                throw VaultError.rollback(
                    message: "The pointer belongs to an older storage generation",
                    seenRevision: seen.revision, foundRevision: pointer.revision)
            }
            let sameGeneration = seen.storageGeneration == nil || seen.storageGeneration == pointer.storageGeneration
            if sameGeneration, pointer.revision < seen.revision {
                throw VaultError.rollback(
                    message: "The pointer names revision \(pointer.revision), older than revision \(seen.revision) seen before",
                    seenRevision: seen.revision, foundRevision: pointer.revision)
            }
            if sameGeneration, pointer.revision == seen.revision,
               let sha = seen.manifestSha256, sha != pointer.manifestSha256 {
                throw VaultError.rollback(
                    message: "The pointer names a different manifest for a revision seen before",
                    seenRevision: seen.revision, foundRevision: pointer.revision)
            }
        }
        let manifest = try VaultCodec.openManifest(
            key: key, bytes: try await mustGet(store, pointer.manifestKey),
            vaultId: header.vaultId, revision: pointer.revision, sha256: pointer.manifestSha256,
            formatVersion: header.formatVersion, storageGeneration: pointer.storageGeneration)
        let state = try await loadState(store: store, key: key, manifest: manifest)
        guard sameCounts(state.counts, manifest.counts) else {
            throw VaultError.integrity("Resolved record counts differ from the manifest counts")
        }
        return VaultSnapshot(
            header: header, readOnly: header.isReadOnly, revision: pointer.revision,
            storageGeneration: pointer.storageGeneration, pointer: pointer, pointerEtag: stored.etag,
            manifest: manifest, state: state)
    }

    // MARK: - Commit

    /// Commit one revision on top of `base`: new media, checkpoint when due,
    /// segment, manifest, then a conditional replacement of the pointer. The
    /// pointer write is the commit. When another writer replaced the pointer
    /// first, nothing visible changes and `.conflict` is returned; read again,
    /// rebase and retry with a new revision and the same `operationId`.
    ///
    /// Refused before any write: a read-only (newer format) vault, an empty or
    /// malformed batch, and a live record for a deleted item without `"undelete": true`.
    static func commit(
        store: VaultObjectStore, key: VaultKey, base: VaultSnapshot, input: VaultCommitInput,
        onSegment: ((String, [VaultRecord]) -> Void)? = nil
    ) async throws -> VaultCommitResult {
        let header = base.header

        // 1. Everything that can refuse does so here, before the first write.
        if base.readOnly || header.formatVersion != VaultFormat.version {
            throw VaultError.unsupportedFormatVersion(
                message: "This vault uses format version \(header.formatVersion); this version writes only version \(VaultFormat.version)",
                formatVersion: header.formatVersion)
        }
        if input.records.isEmpty { throw VaultError.format("A commit needs at least one record") }
        let revision = base.revision + 1
        let storageGeneration = base.pointer != nil ? base.storageGeneration : input.storageGeneration
        let manifestKey = try VaultFormat.manifestKey(revision: revision, operationId: input.operationId)
        var records: [VaultRecord] = []
        var ids = Set<String>()
        for draft in input.records {
            var json = draft.json
            json["rev"] = .int(revision)
            let record = try VaultRecord(validating: .object(json))
            if !ids.insert(record.id).inserted {
                throw VaultError.format("Record \(record.id) appears twice in one commit")
            }
            if base.state.refusalReason(for: record) == .tombstoned { throw VaultError.tombstonedItem(id: record.id) }
            records.append(record)
        }
        for object in input.objects where !VaultRecord.isValidRef(object.key) {
            throw VaultError.format("Object key \(object.key) is not a valid root-relative key")
        }
        let groups = try splitIntoSegments(records)
        var state = base.state
        try state.apply(records)

        // 2. New immutable objects. Each is a new key, written with If-None-Match: *.
        var written: [String] = []
        for object in input.objects {
            try await putNew(store, object.key, object.bytes)
            written.append(object.key)
        }

        var checkpoint = base.manifest?.checkpoint
        var listed = base.manifest?.segments ?? []
        if base.revision > 0, input.checkpoint ?? checkpointDue(base) {
            let checkpointKey = VaultFormat.newCheckpointKey(revision: base.revision)
            let sealed = try VaultCodec.buildCheckpoint(
                key: key,
                checkpoint: VaultCheckpoint(vaultId: header.vaultId, revision: base.revision, records: base.state.checkpointRecords))
            try await putNew(store, checkpointKey, sealed.bytes)
            written.append(checkpointKey)
            checkpoint = VaultManifestCheckpoint(revision: base.revision, key: checkpointKey, sha256: sealed.sha256)
            listed = []
        }

        for group in groups {
            let segmentKey = VaultFormat.newSegmentKey()
            let sealed = try VaultCodec.buildSegment(key: key, vaultId: header.vaultId, segmentKey: segmentKey, records: group)
            onSegment?(segmentKey, group)
            try await putNew(store, segmentKey, sealed.bytes)
            written.append(segmentKey)
            listed.append(VaultManifestSegment(
                key: segmentKey, sha256: sealed.sha256, bytes: sealed.bytes.count,
                firstRevision: revision, lastRevision: revision))
        }

        var manifest = VaultManifest(
            formatVersion: header.formatVersion, vaultId: header.vaultId, storageGeneration: storageGeneration,
            revision: revision,
            previous: base.pointer.map { VaultManifestLink(revision: base.revision, manifestSha256: $0.manifestSha256) },
            operationId: input.operationId, deviceId: input.deviceId, committedAtMs: input.committedAtMs,
            checkpoint: checkpoint, segments: listed, counts: state.counts)
        let sealedManifest = try VaultCodec.buildManifest(key: key, manifest: manifest)
        var manifestSha256 = sealedManifest.sha256
        do {
            try await store.put(manifestKey, bytes: sealedManifest.bytes, condition: .ifNoneMatch)
            written.append(manifestKey)
        } catch VaultError.preconditionFailed {
            // A retry of the same operation on the same base: reuse the manifest
            // that the earlier attempt stored, if it really is the same step.
            let existing = try await mustGet(store, manifestKey)
            manifestSha256 = VaultHash.sha256Hex(existing)
            let earlier = try VaultCodec.openManifest(
                key: key, bytes: existing, vaultId: header.vaultId, revision: revision, sha256: manifestSha256,
                formatVersion: header.formatVersion, storageGeneration: storageGeneration)
            guard earlier.previous?.manifestSha256 == manifest.previous?.manifestSha256 else {
                throw VaultError.storage("Manifest \(manifestKey) already exists for a different predecessor")
            }
            manifest = earlier
            // The pointer must lead to the state the stored manifest describes.
            state = try await loadState(store: store, key: key, manifest: earlier)
        }

        // 3. The commit: replace the pointer only if it is still the one that was read.
        let pointer = try VaultCodec.buildPointer(
            key: key, formatVersion: header.formatVersion, vaultId: header.vaultId, storageGeneration: storageGeneration,
            revision: revision, manifestKey: manifestKey, manifestSha256: manifestSha256)
        let etag: String
        do {
            etag = try await store.put(
                VaultFormat.pointerKey, bytes: pointer.encoded(),
                condition: base.pointerEtag.map { .ifMatch($0) } ?? .ifNoneMatch)
        } catch VaultError.preconditionFailed(_, let status) {
            return .conflict(VaultCommitConflict(
                httpStatus: status, baseRevision: base.revision, attemptedRevision: revision, orphanedKeys: written))
        }
        return .committed(
            revision: revision,
            snapshot: VaultSnapshot(
                header: header, readOnly: base.readOnly, revision: revision, storageGeneration: storageGeneration,
                pointer: pointer, pointerEtag: etag, manifest: manifest, state: state))
    }

    private static func checkpointDue(_ base: VaultSnapshot) -> Bool {
        guard let manifest = base.manifest else { return false }
        let since = base.revision - (manifest.checkpoint?.revision ?? 0)
        let bytes = manifest.segments.reduce(0) { $0 + $1.bytes }
        return since >= checkpointEveryRevisions || bytes > checkpointSegmentBytes
    }

    /// Put a new immutable object. An identical object already there (a retry) is fine.
    private static func putNew(_ store: VaultObjectStore, _ key: String, _ bytes: Data) async throws {
        do {
            try await store.put(key, bytes: bytes, condition: .ifNoneMatch)
        } catch VaultError.preconditionFailed {
            guard let existing = try await store.get(key), existing.bytes == bytes else {
                throw VaultError.storage("Object \(key) already exists with different content")
            }
        }
    }

    /// Greedy split so that each segment's plaintext stays within 1 MiB.
    private static func splitIntoSegments(_ records: [VaultRecord]) throws -> [[VaultRecord]] {
        let overhead = "{\"records\":[]}".utf8.count
        var groups: [[VaultRecord]] = []
        var current: [VaultRecord] = []
        var size = overhead
        for record in records {
            let bytes = VaultJSON.object(record.json).encodedString().utf8.count
            if overhead + bytes > VaultFormat.maxSegmentPlaintextBytes {
                throw VaultError.format("Record \(record.id) alone exceeds the 1 MiB segment limit")
            }
            if size + bytes + (current.isEmpty ? 0 : 1) > VaultFormat.maxSegmentPlaintextBytes {
                groups.append(current)
                current = []
                size = overhead
            }
            size += bytes + (current.isEmpty ? 0 : 1)
            current.append(record)
        }
        groups.append(current)
        return groups
    }
}
