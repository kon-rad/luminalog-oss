import Foundation
import CryptoKit

/// Names, keys and context strings of vault format version 1.
enum VaultFormat {
    static let name = "argo-vault"
    static let version = 1
    static let recordCipher = "A256GCM-envelope-v1"
    static let mediaCipher = "LLM1"

    static let headerKey = "vault/vault.json"
    static let pointerKey = "vault/current"
    static let manifestPrefix = "vault/manifests/"
    static let segmentPrefix = "vault/segments/"
    static let checkpointPrefix = "vault/checkpoints/"
    static let objectPrefix = "vault/objects/"

    /// Largest plaintext a segment may hold.
    static let maxSegmentPlaintextBytes = 1 << 20
    static let maxRevision = 999_999_999_999
    static let defaultChunkSize = 1 << 20

    static let recoveryKdf = "HKDF-SHA256"
    static let recoverySlot = "recovery"

    static let aadKeyCheck = "vault.v1.keycheck"
    static let aadPointer = "vault.v1.pointer"

    static func manifestAad(vaultId: String, revision: Int) -> String {
        "vault.v1.manifest|\(vaultId)|\(revision)"
    }

    static func segmentAad(vaultId: String, segmentKey: String) -> String {
        "vault.v1.segment|\(vaultId)|\(segmentKey)"
    }

    // MARK: - Keys

    static func pad12(_ revision: Int) -> String {
        let digits = String(revision)
        return String(repeating: "0", count: max(0, 12 - digits.count)) + digits
    }

    /// 1 to 64 characters from `A-Z a-z 0-9 -`: the rule for vault ids and operation ids.
    static func isIdentifier(_ text: String) -> Bool {
        let bytes = text.utf8
        return (1...64).contains(bytes.count) && bytes.allSatisfy {
            ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D
        }
    }

    static func manifestKey(revision: Int, operationId: String) throws -> String {
        guard isIdentifier(operationId) else {
            throw VaultError.format("operationId must be 1 to 64 letters, digits or hyphens")
        }
        return manifestPrefix + pad12(revision) + "-" + operationId
    }

    /// Prefix shared by every manifest object of one revision.
    static func manifestRevisionPrefix(_ revision: Int) -> String {
        manifestPrefix + pad12(revision) + "-"
    }

    static func newSegmentKey() -> String {
        let name = VaultHash.randomHex(bytes: 16)
        return segmentPrefix + name.prefix(2) + "/" + name
    }

    static func newCheckpointKey(revision: Int) -> String {
        checkpointPrefix + pad12(revision) + "-" + VaultHash.randomHex(bytes: 16)
    }

    /// A fresh key for new media or a thumbnail.
    static func newObjectKey() -> String {
        let name = VaultHash.randomHex(bytes: 16)
        return objectPrefix + name.prefix(2) + "/" + name
    }

    /// The 12 revision digits of a `<prefix><12 digits>-<tail>` key, when the tail passes `tail`.
    private static func revision(inKey key: String, prefix: String, tail: (String) -> Bool) -> Int? {
        guard key.hasPrefix(prefix) else { return nil }
        let rest = Array(key.utf8.dropFirst(prefix.utf8.count))
        guard rest.count > 13, rest[12] == 0x2D, rest[..<12].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        guard tail(String(decoding: rest[13...], as: UTF8.self)) else { return nil }
        return Int(String(decoding: rest[..<12], as: UTF8.self))
    }

    static func revision(ofManifestKey key: String) -> Int? {
        revision(inKey: key, prefix: manifestPrefix, tail: isIdentifier)
    }

    static func revision(ofCheckpointKey key: String) -> Int? {
        revision(inKey: key, prefix: checkpointPrefix) { VaultHash.isLowerHex($0, count: 32) }
    }

    static func isSegmentKey(_ key: String) -> Bool {
        guard key.hasPrefix(segmentPrefix) else { return false }
        let parts = key.dropFirst(segmentPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && VaultHash.isLowerHex(String(parts[0]), count: 2)
            && VaultHash.isLowerHex(String(parts[1]), count: 32)
    }

    static func isRevision(_ json: VaultJSON?) -> Int? {
        guard let value = json?.safeInt, value >= 1, value <= maxRevision else { return nil }
        return value
    }

    static func isPositiveInt(_ json: VaultJSON?) -> Int? {
        guard let value = json?.safeInt, value >= 1 else { return nil }
        return value
    }
}

// MARK: - Header

/// `vault/vault.json`: identifies the format and carries the wrapped key slots.
struct VaultHeader: Equatable {
    /// The header as stored, including members this version does not know.
    let json: VaultJSONObject
    let formatVersion: Int
    let vaultId: String
    let keySlots: [String: WrappedKey]
    let keyCheck: EncryptedField

    var createdAtMs: Int? { json["createdAtMs"]?.safeInt }
    /// True when the vault declares a newer format version: reads may work, writes are refused.
    var isReadOnly: Bool { formatVersion > VaultFormat.version }

    func encoded() -> Data { VaultJSON.object(json).encodedPrettyData() }
}

/// `vault/current`: names the current manifest and is sealed with the data key.
struct VaultPointer: Equatable {
    let formatVersion: Int
    let vaultId: String
    let storageGeneration: Int
    let revision: Int
    let manifestKey: String
    let manifestSha256: String
    let seal: EncryptedField

    static func sealString(vaultId: String, storageGeneration: Int, revision: Int, manifestSha256: String) -> String {
        "\(vaultId)|\(storageGeneration)|\(revision)|\(manifestSha256)"
    }

    func encoded() -> Data {
        let json: VaultJSON = [
            "format": .string(VaultFormat.name),
            "formatVersion": .int(formatVersion),
            "vaultId": .string(vaultId),
            "storageGeneration": .int(storageGeneration),
            "revision": .int(revision),
            "manifestKey": .string(manifestKey),
            "manifestSha256": .string(manifestSha256),
            "seal": VaultEnvelope.json(seal),
        ]
        return json.encodedPrettyData()
    }
}

struct VaultManifestSegment: Equatable {
    let key: String
    let sha256: String
    let bytes: Int
    let firstRevision: Int
    let lastRevision: Int
}

struct VaultManifestCheckpoint: Equatable {
    let revision: Int
    let key: String
    let sha256: String
}

struct VaultManifestLink: Equatable {
    let revision: Int
    let manifestSha256: String
}

struct VaultManifest: Equatable {
    var formatVersion: Int
    var vaultId: String
    var storageGeneration: Int
    var revision: Int
    /// Nil at revision 1. Otherwise the hash chain link to the preceding manifest.
    var previous: VaultManifestLink?
    var operationId: String
    var deviceId: String
    var committedAtMs: Int
    var checkpoint: VaultManifestCheckpoint?
    var segments: [VaultManifestSegment]
    var counts: [String: Int]

    var json: VaultJSON {
        let countPairs = counts.keys.sorted(by: VaultState.codeUnitLess).map { ($0, VaultJSON.int(counts[$0]!)) }
        return [
            "formatVersion": .int(formatVersion),
            "vaultId": .string(vaultId),
            "storageGeneration": .int(storageGeneration),
            "revision": .int(revision),
            "previous": previous.map { ["revision": .int($0.revision), "manifestSha256": .string($0.manifestSha256)] } ?? .null,
            "operationId": .string(operationId),
            "deviceId": .string(deviceId),
            "committedAtMs": .int(committedAtMs),
            "checkpoint": checkpoint.map {
                ["revision": .int($0.revision), "key": .string($0.key), "sha256": .string($0.sha256)]
            } ?? .null,
            "segments": .array(segments.map {
                ["key": .string($0.key), "sha256": .string($0.sha256), "bytes": .int($0.bytes),
                 "firstRevision": .int($0.firstRevision), "lastRevision": .int($0.lastRevision)]
            }),
            "counts": .object(VaultJSONObject(countPairs)),
        ]
    }
}

/// A sealed object ready to store, with the SHA-256 of its stored bytes.
struct VaultSealedObject: Equatable {
    let bytes: Data
    let sha256: String
}

struct VaultCheckpoint: Equatable {
    let vaultId: String
    let revision: Int
    let records: [VaultRecord]
}

// MARK: - Codec

/// Encode and seal, verify and decode, for each vault object.
enum VaultCodec {

    private static func parseJSON(_ bytes: Data, what: String) throws -> VaultJSON {
        do {
            return try VaultJSON.parse(bytes)
        } catch {
            throw VaultError.format("\(what) is not valid UTF-8 JSON")
        }
    }

    // MARK: Header

    static func buildHeader(key: VaultKey, vaultId: String, createdAtMs: Int, keySlots: [String: WrappedKey]) throws -> VaultHeader {
        guard VaultFormat.isIdentifier(vaultId) else {
            throw VaultError.format("vaultId must be 1 to 64 letters, digits or hyphens")
        }
        let keyCheck = try key.sealEnvelope(vaultId, aad: VaultFormat.aadKeyCheck)
        let slots = keySlots.keys.sorted(by: VaultState.codeUnitLess).map { ($0, VaultEnvelope.json(keySlots[$0]!)) }
        let json = VaultJSONObject([
            ("format", .string(VaultFormat.name)),
            ("formatVersion", .int(VaultFormat.version)),
            ("vaultId", .string(vaultId)),
            ("createdAtMs", .int(createdAtMs)),
            ("ciphers", ["record": .string(VaultFormat.recordCipher), "media": .string(VaultFormat.mediaCipher)]),
            ("recovery", [
                "kdf": .string(VaultFormat.recoveryKdf),
                "salt": .string(String(decoding: RecoveryCode.hkdfSalt, as: UTF8.self)),
                "info": .string(String(decoding: RecoveryCode.hkdfInfo, as: UTF8.self)),
                "codeAlphabet": .string(String(RecoveryCode.alphabet)),
            ]),
            ("keySlots", .object(VaultJSONObject(slots))),
            ("keyCheck", VaultEnvelope.json(keyCheck)),
        ])
        return VaultHeader(json: json, formatVersion: VaultFormat.version, vaultId: vaultId, keySlots: keySlots, keyCheck: keyCheck)
    }

    /// Decode and validate a header. A `formatVersion` above this codec's is
    /// accepted here when the version 1 layout still parses; the vault is then
    /// read-only. A header that does not parse is refused.
    static func parseHeader(_ bytes: Data) throws -> VaultHeader {
        let parsed = try parseJSON(bytes, what: "Header")
        guard let h = parsed.objectValue, h["format"]?.stringValue == VaultFormat.name else {
            throw VaultError.format("Not an argo-vault header")
        }
        guard let version = VaultFormat.isPositiveInt(h["formatVersion"]) else {
            throw VaultError.format("Header formatVersion must be a positive integer")
        }
        func refuse(_ why: String) -> VaultError {
            version > VaultFormat.version
                ? .unsupportedFormatVersion(message: "Format version \(version) is not readable by this version: \(why)", formatVersion: version)
                : .format("Header: \(why)")
        }
        guard let vaultId = h["vaultId"]?.stringValue, VaultFormat.isIdentifier(vaultId) else { throw refuse("bad vaultId") }
        guard h["createdAtMs"]?.isNumber == true else { throw refuse("bad createdAtMs") }
        guard h["ciphers"]?.objectValue != nil,
              h["ciphers"]?["record"]?.stringValue == VaultFormat.recordCipher,
              h["ciphers"]?["media"]?.stringValue == VaultFormat.mediaCipher
        else { throw refuse("unknown ciphers") }
        let r = h["recovery"]
        guard r?.objectValue != nil,
              r?["kdf"]?.stringValue == VaultFormat.recoveryKdf,
              r?["salt"]?.stringValue.map({ Data($0.utf8) }) == RecoveryCode.hkdfSalt,
              r?["info"]?.stringValue.map({ Data($0.utf8) }) == RecoveryCode.hkdfInfo,
              r?["codeAlphabet"]?.stringValue == String(RecoveryCode.alphabet)
        else { throw refuse("unknown recovery parameters") }
        guard let slotsObject = h["keySlots"]?.objectValue else { throw refuse("keySlots must be an object") }
        var slots: [String: WrappedKey] = [:]
        for pair in slotsObject.pairs {
            guard let slot = VaultEnvelope.wrappedKey(pair.value) else { throw refuse("key slot \(pair.key) is malformed") }
            slots[pair.key] = slot
        }
        guard let keyCheck = VaultEnvelope.field(h["keyCheck"]) else { throw refuse("keyCheck is not a field envelope") }
        return VaultHeader(json: h, formatVersion: version, vaultId: vaultId, keySlots: slots, keyCheck: keyCheck)
    }

    /// Prove `key` is this vault's data key. Throws `.key` otherwise.
    static func verifyKeyCheck(key: VaultKey, header: VaultHeader) throws {
        guard let opened = try? key.openEnvelope(header.keyCheck, aad: VaultFormat.aadKeyCheck) else {
            throw VaultError.key("This key does not open the vault")
        }
        guard Data(opened.utf8) == Data(header.vaultId.utf8) else {
            throw VaultError.integrity("keyCheck does not name this vault")
        }
    }

    /// Unwrap the data key from the header's `recovery` slot and prove it
    /// against `keyCheck`. Needs nothing but the header and the code.
    static func unlock(header: VaultHeader, recoveryCode: String) throws -> VaultKey {
        guard let slot = header.keySlots[VaultFormat.recoverySlot] else {
            throw VaultError.key("This vault has no recovery key slot")
        }
        guard let raw = try? RecoveryCode.unwrap(slot, code: recoveryCode) else {
            throw VaultError.key("The recovery code does not open this vault")
        }
        let key = try VaultKey(raw)
        try verifyKeyCheck(key: key, header: header)
        return key
    }

    /// Wrap the data key under the key-encryption key derived from a recovery code.
    static func wrapForRecoveryCode(key: VaultKey, recoveryCode: String) -> WrappedKey {
        RecoveryCode.wrap(dek: key.symmetricKey, code: recoveryCode)
    }

    // MARK: Pointer

    static func buildPointer(
        key: VaultKey, formatVersion: Int = VaultFormat.version, vaultId: String, storageGeneration: Int,
        revision: Int, manifestKey: String, manifestSha256: String
    ) throws -> VaultPointer {
        let sealString = VaultPointer.sealString(
            vaultId: vaultId, storageGeneration: storageGeneration, revision: revision, manifestSha256: manifestSha256)
        return VaultPointer(
            formatVersion: formatVersion, vaultId: vaultId, storageGeneration: storageGeneration, revision: revision,
            manifestKey: manifestKey, manifestSha256: manifestSha256,
            seal: try key.sealEnvelope(sealString, aad: VaultFormat.aadPointer)
        )
    }

    /// Decode a pointer and verify its seal against the header's vault.
    static func openPointer(key: VaultKey, bytes: Data, header: VaultHeader) throws -> VaultPointer {
        let parsed = try parseJSON(bytes, what: "Pointer")
        guard let p = parsed.objectValue, p["format"]?.stringValue == VaultFormat.name else {
            throw VaultError.format("Not an argo-vault pointer")
        }
        guard let formatVersion = VaultFormat.isPositiveInt(p["formatVersion"]) else {
            throw VaultError.format("Pointer formatVersion must be a positive integer")
        }
        guard
            let vaultId = p["vaultId"]?.stringValue,
            let storageGeneration = VaultFormat.isPositiveInt(p["storageGeneration"]),
            let revision = VaultFormat.isRevision(p["revision"]),
            let manifestKey = p["manifestKey"]?.stringValue,
            VaultHash.isHex64(p["manifestSha256"]), let manifestSha256 = p["manifestSha256"]?.stringValue,
            let seal = VaultEnvelope.field(p["seal"])
        else { throw VaultError.format("Pointer is malformed") }
        let pointer = VaultPointer(
            formatVersion: formatVersion, vaultId: vaultId, storageGeneration: storageGeneration, revision: revision,
            manifestKey: manifestKey, manifestSha256: manifestSha256, seal: seal)
        guard let sealed = try? key.openEnvelope(seal, aad: VaultFormat.aadPointer) else {
            throw VaultError.integrity("Pointer seal does not open")
        }
        let expected = VaultPointer.sealString(
            vaultId: vaultId, storageGeneration: storageGeneration, revision: revision, manifestSha256: manifestSha256)
        // Compared as bytes: Swift string equality would also accept a canonically equivalent form.
        guard Data(sealed.utf8) == Data(expected.utf8) else { throw VaultError.integrity("Pointer does not match its seal") }
        guard Data(vaultId.utf8) == Data(header.vaultId.utf8) else { throw VaultError.integrity("Pointer belongs to another vault") }
        guard formatVersion == header.formatVersion else {
            throw VaultError.integrity("Pointer and header disagree on formatVersion")
        }
        guard VaultFormat.revision(ofManifestKey: manifestKey) == revision else {
            throw VaultError.integrity("Pointer manifestKey does not match its revision")
        }
        return pointer
    }

    // MARK: Manifest

    static func buildManifest(key: VaultKey, manifest: VaultManifest) throws -> VaultSealedObject {
        _ = try decodeManifest(manifest.json, declaredVersion: manifest.formatVersion)
        let envelope = try key.sealEnvelope(
            manifest.json.encodedString(),
            aad: VaultFormat.manifestAad(vaultId: manifest.vaultId, revision: manifest.revision))
        let bytes = VaultEnvelope.objectBytes(envelope)
        return VaultSealedObject(bytes: bytes, sha256: VaultHash.sha256Hex(bytes))
    }

    private static func decodeManifest(_ json: VaultJSON, declaredVersion: Int) throws -> VaultManifest {
        func refuse(_ why: String) -> VaultError {
            declaredVersion > VaultFormat.version
                ? .unsupportedFormatVersion(
                    message: "Format version \(declaredVersion) is not readable by this version: manifest \(why)",
                    formatVersion: declaredVersion)
                : .format("Manifest: \(why)")
        }
        guard let m = json.objectValue else { throw refuse("is not an object") }
        guard let formatVersion = VaultFormat.isPositiveInt(m["formatVersion"]) else { throw refuse("bad formatVersion") }
        guard let vaultId = m["vaultId"]?.stringValue,
              let storageGeneration = VaultFormat.isPositiveInt(m["storageGeneration"]),
              let revision = VaultFormat.isRevision(m["revision"])
        else { throw refuse("bad identity fields") }

        var previous: VaultManifestLink?
        if m["previous"] != .null {
            guard let p = m["previous"]?.objectValue, let prevRevision = VaultFormat.isRevision(p["revision"]),
                  VaultHash.isHex64(p["manifestSha256"]), let sha = p["manifestSha256"]?.stringValue
            else { throw refuse("bad previous") }
            previous = VaultManifestLink(revision: prevRevision, manifestSha256: sha)
        }
        guard let operationId = m["operationId"]?.stringValue, VaultFormat.isIdentifier(operationId) else {
            throw refuse("bad operationId")
        }
        guard let deviceId = m["deviceId"]?.stringValue, let committedAt = m["committedAtMs"]?.doubleValue else {
            throw refuse("bad device or time")
        }

        var checkpoint: VaultManifestCheckpoint?
        if m["checkpoint"] != .null {
            guard let c = m["checkpoint"]?.objectValue, let checkpointRevision = VaultFormat.isRevision(c["revision"]),
                  let key = c["key"]?.stringValue, VaultHash.isHex64(c["sha256"]), let sha = c["sha256"]?.stringValue
            else { throw refuse("bad checkpoint") }
            guard VaultFormat.revision(ofCheckpointKey: key) == checkpointRevision else {
                throw refuse("checkpoint key does not match its revision")
            }
            checkpoint = VaultManifestCheckpoint(revision: checkpointRevision, key: key, sha256: sha)
        }

        guard let segmentValues = m["segments"]?.arrayValue else { throw refuse("segments must be an array") }
        var segments: [VaultManifestSegment] = []
        for s in segmentValues {
            guard s.objectValue != nil,
                  let key = s["key"]?.stringValue, VaultFormat.isSegmentKey(key),
                  VaultHash.isHex64(s["sha256"]), let sha = s["sha256"]?.stringValue,
                  let bytes = VaultFormat.isPositiveInt(s["bytes"]),
                  let first = VaultFormat.isRevision(s["firstRevision"]),
                  let last = VaultFormat.isRevision(s["lastRevision"]),
                  first <= last
            else { throw refuse("bad segment entry") }
            segments.append(VaultManifestSegment(key: key, sha256: sha, bytes: bytes, firstRevision: first, lastRevision: last))
        }

        guard let countsObject = m["counts"]?.objectValue else { throw refuse("bad counts") }
        var counts: [String: Int] = [:]
        for pair in countsObject.pairs {
            guard let n = pair.value.safeInt, n >= 0 else { throw refuse("bad counts") }
            counts[pair.key] = n
        }
        return VaultManifest(
            formatVersion: formatVersion, vaultId: vaultId, storageGeneration: storageGeneration, revision: revision,
            previous: previous, operationId: operationId, deviceId: deviceId,
            committedAtMs: Int(exactly: committedAt.rounded()) ?? 0,
            checkpoint: checkpoint, segments: segments, counts: counts)
    }

    /// Verify a manifest object against the hash and revision an authenticated
    /// parent named for it, then decode it.
    static func openManifest(
        key: VaultKey, bytes: Data, vaultId: String, revision: Int, sha256: String, formatVersion: Int,
        storageGeneration: Int? = nil
    ) throws -> VaultManifest {
        guard VaultHash.sha256Hex(bytes) == sha256 else {
            throw VaultError.integrity("Manifest revision \(revision) does not match its recorded SHA-256")
        }
        let envelope = try VaultEnvelope.fieldFromObjectBytes(bytes, what: "Manifest")
        let text = try key.openEnvelope(envelope, aad: VaultFormat.manifestAad(vaultId: vaultId, revision: revision))
        guard let parsed = try? VaultJSON.parse(text) else { throw VaultError.format("Manifest plaintext is not JSON") }
        let m = try decodeManifest(parsed, declaredVersion: formatVersion)
        guard Data(m.vaultId.utf8) == Data(vaultId.utf8), m.revision == revision else {
            throw VaultError.integrity("Manifest names another vault or revision")
        }
        guard m.formatVersion == formatVersion else {
            throw VaultError.integrity("Manifest formatVersion differs from the header: possible downgrade")
        }
        if let storageGeneration, m.storageGeneration != storageGeneration {
            throw VaultError.integrity("Manifest storageGeneration differs from the pointer")
        }
        let linkIsRight = m.revision == 1 ? m.previous == nil : m.previous?.revision == m.revision - 1
        guard linkIsRight else {
            throw VaultError.integrity("Manifest previous link does not name the preceding revision")
        }
        if let checkpoint = m.checkpoint, checkpoint.revision >= m.revision {
            throw VaultError.integrity("Manifest checkpoint is not older than the manifest")
        }
        // Segments are newer than the checkpoint and in revision order. One revision
        // may span several segments, so equal revisions are allowed side by side.
        let covered = m.checkpoint?.revision ?? 0
        var last = 0
        for s in m.segments {
            if s.firstRevision <= covered || s.firstRevision < last || s.lastRevision > m.revision {
                throw VaultError.integrity("Manifest segments are out of order or outside the revision range")
            }
            last = s.lastRevision
        }
        return m
    }

    // MARK: Segment

    static func segmentPlaintext(_ records: [VaultRecord]) -> String {
        let json: VaultJSON = ["records": .array(records.map { .object($0.json) })]
        return json.encodedString()
    }

    static func buildSegment(key: VaultKey, vaultId: String, segmentKey: String, records: [VaultRecord]) throws -> VaultSealedObject {
        guard VaultFormat.isSegmentKey(segmentKey) else { throw VaultError.format("Not a segment key") }
        let plaintext = segmentPlaintext(records)
        guard plaintext.utf8.count <= VaultFormat.maxSegmentPlaintextBytes else {
            throw VaultError.format("Segment plaintext exceeds 1 MiB")
        }
        let envelope = try key.sealEnvelope(plaintext, aad: VaultFormat.segmentAad(vaultId: vaultId, segmentKey: segmentKey))
        let bytes = VaultEnvelope.objectBytes(envelope)
        return VaultSealedObject(bytes: bytes, sha256: VaultHash.sha256Hex(bytes))
    }

    static func openSegment(key: VaultKey, bytes: Data, vaultId: String, entry: VaultManifestSegment) throws -> [VaultRecord] {
        guard bytes.count == entry.bytes, VaultHash.sha256Hex(bytes) == entry.sha256 else {
            throw VaultError.integrity("Segment \(entry.key) does not match its recorded size and SHA-256")
        }
        let envelope = try VaultEnvelope.fieldFromObjectBytes(bytes, what: "Segment")
        let text = try key.openEnvelope(envelope, aad: VaultFormat.segmentAad(vaultId: vaultId, segmentKey: entry.key))
        guard text.utf8.count <= VaultFormat.maxSegmentPlaintextBytes else {
            throw VaultError.format("Segment plaintext exceeds 1 MiB")
        }
        guard let parsed = try? VaultJSON.parse(text) else { throw VaultError.format("Segment plaintext is not JSON") }
        guard parsed.objectValue != nil, let values = parsed["records"]?.arrayValue else {
            throw VaultError.format("Segment has no records array")
        }
        let records = try values.map { try VaultRecord(validating: $0) }
        for record in records where record.rev < entry.firstRevision || record.rev > entry.lastRevision {
            throw VaultError.integrity("Segment \(entry.key) holds a record outside its revision range")
        }
        return records
    }

    // MARK: Checkpoint

    static func buildCheckpoint(
        key: VaultKey, checkpoint: VaultCheckpoint, chunkSize: Int = VaultFormat.defaultChunkSize
    ) throws -> VaultSealedObject {
        let json: VaultJSON = [
            "vaultId": .string(checkpoint.vaultId),
            "revision": .int(checkpoint.revision),
            "records": .array(checkpoint.records.map { .object($0.json) }),
        ]
        let bytes = try VaultMedia.encrypt(Data(json.encodedString().utf8), key: key, chunkSize: chunkSize)
        return VaultSealedObject(bytes: bytes, sha256: VaultHash.sha256Hex(bytes))
    }

    static func openCheckpoint(key: VaultKey, bytes: Data, vaultId: String, entry: VaultManifestCheckpoint) throws -> VaultCheckpoint {
        guard VaultHash.sha256Hex(bytes) == entry.sha256 else {
            throw VaultError.integrity("Checkpoint \(entry.key) does not match its recorded SHA-256")
        }
        let parsed = try parseJSON(try VaultMedia.decrypt(bytes, key: key), what: "Checkpoint")
        guard parsed.objectValue != nil, let values = parsed["records"]?.arrayValue else {
            throw VaultError.format("Checkpoint has no records array")
        }
        guard parsed["vaultId"]?.stringValue.map({ Data($0.utf8) }) == Data(vaultId.utf8),
              parsed["revision"]?.doubleValue == Double(entry.revision)
        else { throw VaultError.integrity("Checkpoint names another vault or revision") }
        let records = try values.map { try VaultRecord(validating: $0) }
        var seen = Set<String>()
        for record in records {
            if record.rev > entry.revision { throw VaultError.integrity("Checkpoint holds a record newer than itself") }
            if !seen.insert(record.id).inserted { throw VaultError.integrity("Checkpoint holds \(record.id) twice") }
        }
        return VaultCheckpoint(vaultId: vaultId, revision: entry.revision, records: records)
    }
}

/// The LLM1 container for in-memory payloads (checkpoints, small media),
/// through the app's `MediaCipher`.
///
/// `MediaCipher` works on files, so the payload passes through a private
/// temporary directory that is removed before returning.
enum VaultMedia {

    static func encrypt(_ plaintext: Data, key: VaultKey, chunkSize: Int = VaultFormat.defaultChunkSize) throws -> Data {
        guard chunkSize >= 1, chunkSize <= Int(UInt32.max) else {
            throw VaultError.format("Chunk size must be a positive UInt32")
        }
        return try withScratchFiles { source, destination in
            try plaintext.write(to: source, options: Self.writeOptions)
            try MediaCipher(key: key.symmetricKey, chunkSize: chunkSize).encryptFile(at: source, to: destination)
            return try Data(contentsOf: destination)
        }
    }

    static func decrypt(_ container: Data, key: VaultKey) throws -> Data {
        guard container.count >= 8, container.prefix(4) == MediaCipher.magic else {
            throw VaultError.format("Not an LLM1 container")
        }
        return try withScratchFiles { source, destination in
            try container.write(to: source, options: Self.writeOptions)
            do {
                try MediaCipher(key: key.symmetricKey).decryptFile(at: source, to: destination)
            } catch MediaCipherError.malformedFile {
                throw VaultError.format("Truncated LLM1 chunk")
            } catch MediaCipherError.decryptionFailed {
                throw VaultError.integrity("LLM1 chunk does not authenticate")
            }
            return try Data(contentsOf: destination)
        }
    }

    private static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        return [.atomic, .completeFileProtectionUnlessOpen]
        #else
        return [.atomic]
        #endif
    }

    private static func withScratchFiles<T>(_ body: (_ source: URL, _ destination: URL) throws -> T) throws -> T {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-llm1-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(directory.appendingPathComponent("in"), directory.appendingPathComponent("out"))
    }
}
