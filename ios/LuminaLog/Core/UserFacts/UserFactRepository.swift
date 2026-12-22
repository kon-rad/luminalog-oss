import Foundation
import FirebaseFirestore
import OSLog

protocol UserFactRepository: AnyObject {
    /// Every fact, tombstones included. [] when signed out or the key is unavailable.
    /// Undecodable docs are skipped.
    func all() async throws -> [UserFact]
    @MainActor func cached(accountID: String) async throws -> [UserFact]
    /// Writes (replaces) the doc at `fact.id`.
    func save(_ fact: UserFact) async throws
    func saveBatch(_ facts: [UserFact], progress: UserFactExtractionState?) async throws
    /// Hard delete. Used for a fact whose every source entry was deleted.
    func delete(id: String) async throws
    /// Hard-deletes every fact, tombstones included ("Forget everything").
    func deleteAll() async throws
    /// The extraction bookkeeping. The default state when none is stored or signed out.
    func state() async throws -> UserFactExtractionState
    /// Replaces the whole state doc, `learning` included. For the user's own switches.
    func saveState(_ state: UserFactExtractionState) async throws
    /// Writes only the fields the reconciler owns (`processed`, `failures`, `skipped`,
    /// `promptVersion`), each replaced whole; `learning` is never touched, so a run
    /// can't undo "Forget everything" or a pause that landed while it was writing.
    func saveExtractionProgress(_ state: UserFactExtractionState) async throws
}

extension UserFactRepository {
    func saveBatch(_ facts: [UserFact], progress: UserFactExtractionState?) async throws {
        for fact in facts { try await save(fact) }
        if let progress { try await saveExtractionProgress(progress) }
    }

    @MainActor func cached(accountID: String) async throws -> [UserFact] { [] }
}

enum UserFactRepositoryError: Error {
    case signedOut
    case keyUnavailable
    case accountChanged
}

/// A complete decoded snapshot. Cache and pending-write metadata are exposed so
/// a derived index never mistakes a partial or offline result for server truth.
struct UserFactGraphSnapshot {
    let facts: [UserFact]
    let isFromCache: Bool
    let hasPendingWrites: Bool
    let keyGeneration: UUID
}

enum UserFactGraphDecoding {
    /// The legacy reader tolerates damaged optional fields. Index migration
    /// must fail instead of silently dropping owner proposals or metadata.
    static func decode(_ data: [String: Any], id: String, cipher: FieldCipher) throws -> UserFact {
        func validateKeys(_ json: String, allowed: Set<String>, field: String) throws {
            guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  Set(object.keys).isSubset(of: allowed) else {
                throw MappingDecryptionError.missingField("userFacts.\(field)")
            }
        }
        func requireValid(_ name: String, nullable: Bool = false, _ valid: (Any) -> Bool) throws {
            guard let value = data[name] else { return }
            if value is NSNull {
                if nullable { return }
                throw MappingDecryptionError.missingField("userFacts.\(name)")
            }
            guard valid(value) else { throw MappingDecryptionError.missingField("userFacts.\(name)") }
        }
        try requireValid("origin") { ($0 as? String).flatMap(UserFactOrigin.init(rawValue:)) != nil }
        try requireValid("userAuthored") { $0 is Bool }
        try requireValid("evidence") { $0 is [String] }
        try requireValid("supersededBy", nullable: true) { $0 is String }
        try requireValid("model") { $0 is String }
        try requireValid("promptVersion") { $0 is Int }
        for name in ["firstObservedAt", "lastConfirmedAt", "validFrom", "validTo", "createdAt", "updatedAt"] {
            try requireValid(name, nullable: name == "validFrom" || name == "validTo") { $0 is Timestamp }
        }
        if let raw = data["proposal"], !(raw is NSNull) {
            guard let json = try cipher.openedIfPresent(raw, UserFact.proposalContext) else {
                throw MappingDecryptionError.missingField("userFacts.proposal")
            }
            try validateKeys(json, allowed: ["kind", "statement", "validTo", "reason", "evidence"], field: "proposal")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            _ = try decoder.decode(UserFactProposal.self, from: Data(json.utf8))
        }
        if let raw = data["meta"], !(raw is NSNull) {
            guard let json = try cipher.openedIfPresent(raw, UserFact.metaContext) else {
                throw MappingDecryptionError.missingField("userFacts.meta")
            }
            try validateKeys(json, allowed: ["v", "memoryKind", "importance", "beatLinks"], field: "meta")
            if let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
               let beats = object["beatLinks"] as? [[String: Any]] {
                for beat in beats {
                    guard Set(beat.keys).isSubset(of: ["entryId", "beatId", "beatText"]) else {
                        throw MappingDecryptionError.missingField("userFacts.meta.beatLinks")
                    }
                }
            }
            let meta = try JSONDecoder().decode(UserFactMeta.self, from: Data(json.utf8))
            guard meta.v == 1 else { throw MappingDecryptionError.missingField("userFacts.meta.version") }
        }
        return try UserFact(firestore: data, id: id, cipher: cipher)
    }
}
