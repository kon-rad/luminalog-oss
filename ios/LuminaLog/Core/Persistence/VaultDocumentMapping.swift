import Foundation
import FirebaseFirestore

// Documents the app already knows how to encode, stored as generic vault records.
//
// The migrator copies a Firestore document into a generic record with one rule
// (`mapGeneric` in packages/argo-vault-migrate/src/mapping.ts): every encrypted
// field becomes a sealed field under the same AAD string, every other field is
// plain metadata, and a timestamp becomes epoch milliseconds under its name plus
// `Ms`. This file applies the same rule to the document body the Firestore
// mapping produces, and reverses it, so a record this app writes is the record
// the migrator would have written, and the existing decoders read both.
//
// It lives beside the Firestore mappings, outside Core/Vault, because it uses
// the Firestore `Timestamp` value type those mappings are written in. It reads
// and writes no database.
//
// `Timestamp` is the only Firebase type used here. Nothing in this file reads
// or writes Firestore.

/// Record IDs shared with the web client and the migrator.
enum VaultRecordIds {
    static let profile = "profile"
    static let preferences = "preferences"
    static let dailyReportPrefix = "report:daily:"
    static let encouragementPrefix = "report:encouragement:"
    static let mirrorInputsPrefix = "report:mirror-inputs:"
    static let statePrefix = "state:"
    static let factExtractionState = "state:extraction"
}

struct VaultDocumentSpec {
    let type: String
    var kind: String?
    /// The record ID is this prefix followed by the document ID.
    let idPrefix: String
    /// Field name and the AAD string it is sealed under.
    let encrypted: [(name: String, aad: String)]
    /// Timestamp fields tried in order for `createdAtMs` and `updatedAtMs`.
    let created: [String]
    let updated: [String]
    /// Plain fields that hold a timestamp. Stored in `meta` as `<name>Ms`.
    let timestamps: Set<String>
    /// Last resort for `createdAtMs` when the document has no timestamp.
    var createdFromId: ((String) -> Int?)?

    func recordId(_ documentId: String) -> String { idPrefix + documentId }

    func documentId(_ recordId: String) -> String? {
        recordId.hasPrefix(idPrefix) ? String(recordId.dropFirst(idPrefix.count)) : nil
    }

    static let dailyReport = VaultDocumentSpec(
        type: "report", kind: "daily", idPrefix: VaultRecordIds.dailyReportPrefix,
        encrypted: [
            ("insights", "dailyReports.insights"), ("findings", "dailyReports.findings"),
            ("question", "dailyReports.question"), ("emotionSummary", "dailyReports.emotionSummary"),
        ],
        created: ["generatedAt", "createdAt"], updated: ["updatedAt", "generatedAt"],
        timestamps: ["generatedAt", "createdAt", "updatedAt"],
        createdFromId: { id in
            // `<date>_<millis>`; older documents are the date alone.
            if let underscore = id.lastIndex(of: "_") {
                let suffix = id[id.index(after: underscore)...]
                if (10...16).contains(suffix.count), suffix.allSatisfy(\.isASCII), let ms = Int(suffix) { return ms }
            }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            return formatter.date(from: String(id.prefix(10))).map { Int($0.timeIntervalSince1970 * 1000) }
        })

    static let encouragement = VaultDocumentSpec(
        type: "report", kind: "encouragement", idPrefix: VaultRecordIds.encouragementPrefix,
        encrypted: [("text", "dailyEncouragements.text")],
        created: ["createdAt"], updated: ["deliveredAt", "createdAt"], timestamps: ["createdAt", "deliveredAt"])

    static let mirrorInputs = VaultDocumentSpec(
        type: "report", kind: "mirror-inputs", idPrefix: VaultRecordIds.mirrorInputsPrefix,
        encrypted: [
            ("sources", "dailyEncouragementInputs.sources"), ("system", "dailyEncouragementInputs.system"),
            ("user", "dailyEncouragementInputs.user"), ("carousel", "dailyEncouragementInputs.carousel"),
        ],
        created: ["createdAt"], updated: ["createdAt"], timestamps: ["createdAt"])

    static let userFact = VaultDocumentSpec(
        type: "memory", kind: nil, idPrefix: "",
        encrypted: [
            ("category", UserFact.categoryContext), ("subject", UserFact.subjectContext),
            ("statement", UserFact.statementContext), ("proposal", UserFact.proposalContext),
            ("meta", UserFact.metaContext),
        ],
        created: ["createdAt", "firstObservedAt"], updated: ["updatedAt", "lastConfirmedAt", "createdAt"],
        timestamps: ["firstObservedAt", "lastConfirmedAt", "validFrom", "validTo", "createdAt", "updatedAt"])

    static let factState = VaultDocumentSpec(
        type: "state", kind: nil, idPrefix: VaultRecordIds.statePrefix, encrypted: [],
        created: ["createdAt"], updated: ["updatedAt"], timestamps: ["createdAt", "updatedAt"])
}

enum VaultDocumentMapping {

    /// Nearest millisecond: a `Date` at a whole millisecond becomes a timestamp
    /// a few nanoseconds short of it, which must not lose that millisecond.
    static func ms(_ timestamp: Timestamp) -> Int {
        Int(timestamp.seconds) * 1000 + (Int(timestamp.nanoseconds) + 500_000) / 1_000_000
    }

    static func timestamp(ms: Int) -> Timestamp {
        let seconds = Int((Double(ms) / 1000).rounded(.down))
        return Timestamp(seconds: Int64(seconds), nanoseconds: Int32((ms - seconds * 1000) * 1_000_000))
    }

    /// Plain JSON for a metadata value, as the migrator's `plainJson` writes it.
    static func plainJSON(_ value: Any) throws -> VaultJSON {
        if value is NSNull { return .null }
        if let text = value as? String { return .string(text) }
        if let stamp = value as? Timestamp { return .int(ms(stamp)) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            guard CFNumberIsFloatType(number) else { return .int(number.intValue) }
            let double = number.doubleValue
            return double.isFinite ? .double(double) : .null
        }
        if let list = value as? [Any] { return .array(try list.map(plainJSON)) }
        if let object = value as? [String: Any] {
            var out = VaultJSONObject()
            for key in object.keys.sorted() {
                guard let inner = object[key] else { continue }
                if let stamp = inner as? Timestamp {
                    out[key + "Ms"] = .int(ms(stamp))
                } else {
                    out[key] = try plainJSON(inner)
                }
            }
            return .object(out)
        }
        throw VaultError.format("A document value cannot be stored as JSON")
    }

    /// The Foundation value the Firestore decoders expect for a metadata value.
    static func foundation(_ json: VaultJSON) -> Any {
        switch json {
        case .null: return NSNull()
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .string(let value): return value
        case .array(let items): return items.map(foundation)
        case .object(let object):
            var out: [String: Any] = [:]
            for pair in object.pairs { out[pair.key] = foundation(pair.value) }
            return out
        }
    }

    /// A document body, in the shape `firestoreData(cipher:)` produces, as a generic record.
    static func record(_ spec: VaultDocumentSpec, documentId: String, data: [String: Any]) throws -> VaultRecordDraft {
        let sealedNames = Set(spec.encrypted.map(\.name))
        var fields: [(String, VaultSealedField)] = []
        for (name, aad) in spec.encrypted {
            guard let value = data[name] else { continue }
            guard let envelope = EncryptedField(data: value) else {
                throw VaultError.format("Field \(name) is not an encrypted envelope")
            }
            fields.append((name, VaultSealedField(aad: aad, envelope: envelope)))
        }
        var meta = VaultJSONObject()
        for key in data.keys.sorted() where !sealedNames.contains(key) {
            guard let value = data[key] else { continue }
            if EncryptedField(data: value) != nil { throw VaultError.format("Unknown encrypted field \(key)") }
            if let stamp = value as? Timestamp {
                meta[key + "Ms"] = .int(ms(stamp))
            } else {
                meta[key] = try plainJSON(value)
            }
        }
        func pick(_ names: [String]) -> Int? {
            for name in names {
                if let stamp = data[name] as? Timestamp { return ms(stamp) }
            }
            return nil
        }
        let created = pick(spec.created) ?? spec.createdFromId?(documentId) ?? 0
        return VaultRecordDraft.generic(
            type: spec.type, id: spec.recordId(documentId), createdAtMs: created,
            updatedAtMs: pick(spec.updated) ?? created, kind: spec.kind, fields: fields, meta: meta)
    }

    /// The document body a generic record stands for, for the existing `init(firestore:)` decoders.
    static func document(_ spec: VaultDocumentSpec, record: VaultJSONObject) -> [String: Any] {
        var data: [String: Any] = [:]
        for pair in record["meta"]?.objectValue?.pairs ?? [] {
            if pair.value.isNull { continue }
            if pair.key.hasSuffix("Ms"), let ms = pair.value.safeInt {
                let name = String(pair.key.dropLast(2))
                if spec.timestamps.contains(name) {
                    data[name] = timestamp(ms: ms)
                    continue
                }
            }
            data[pair.key] = foundation(pair.value)
        }
        for pair in record["fields"]?.objectValue?.pairs ?? [] {
            if let field = VaultSealedField(json: pair.value) { data[pair.key] = field.envelope.firestoreData }
        }
        return data
    }

    /// A whole-record write: creates the item or replaces what the head holds.
    static func replace(_ draft: VaultRecordDraft) -> VaultMutation {
        .upsert(VaultUpsert(
            id: draft.json["id"]?.stringValue ?? "", itemType: draft.json["t"]?.stringValue ?? "", baseRev: nil,
            result: draft.json, patch: nil, onDivergence: .overwrite))
    }
}
