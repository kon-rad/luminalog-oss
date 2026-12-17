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

/// `UserFactRepository` backed by `userFacts/{uid}/facts/{id}` and
/// `userFacts/{uid}/state/extraction`.
@MainActor
final class FirestoreUserFactRepository: UserFactRepository {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "user-facts")

    private let db: Firestore
    private let auth: AuthService
    private let keys: UserKeyStore

    init(auth: AuthService, keys: UserKeyStore, db: Firestore = Firestore.firestore()) {
        self.db = db
        self.auth = auth
        self.keys = keys
    }

    private func facts(_ uid: String) -> CollectionReference {
        db.collection("userFacts").document(uid).collection("facts")
    }

    private func stateDoc(_ uid: String) -> DocumentReference {
        db.collection("userFacts").document(uid).collection("state").document("extraction")
    }

    func cached(accountID: String) async throws -> [UserFact] {
        guard auth.currentUserId == accountID else { throw UserFactRepositoryError.signedOut }
        let snap = try await facts(accountID).getDocuments(source: .cache)
        guard auth.currentUserId == accountID, keys.ownerID == accountID, let cipher = keys.currentCipher else {
            throw UserFactRepositoryError.keyUnavailable
        }
        return snap.documents.compactMap { try? UserFact(firestore: $0.data(), id: $0.documentID, cipher: cipher) }
    }

    func all() async throws -> [UserFact] {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { return [] }
        // Facts are written only by this device's extraction and edits, so the
        // server is asked at most once per gate window (see `ServerReadGate`).
        let key = "userFacts:" + uid
        let snap = try await facts(uid).getDocuments(source: ServerReadGate.shared.source(for: key))
        if !snap.metadata.isFromCache { ServerReadGate.shared.confirm(key) }
        return snap.documents.compactMap { doc in
            do {
                return try UserFact(firestore: doc.data(), id: doc.documentID, cipher: cipher)
            } catch {
                Self.logger.error("skipping undecodable user fact \(doc.documentID, privacy: .public)")
                return nil
            }
        }
    }

    /// Unlike `all()`, an undecodable document fails the entire read. The
    /// caller must not infer deletions from an incomplete account snapshot.
    func graphSnapshot(accountID: String) async throws -> UserFactGraphSnapshot {
        guard auth.currentUserId == accountID else { throw UserFactRepositoryError.signedOut }
        guard keys.ownerID == accountID, let cipher = keys.currentCipher else {
            throw UserFactRepositoryError.keyUnavailable
        }
        let generation = keys.generation
        let snapshot = try await facts(accountID).getDocuments()
        guard auth.currentUserId == accountID, keys.ownerID == accountID,
              keys.generation == generation, keys.currentCipher != nil else {
            throw UserFactRepositoryError.accountChanged
        }
        let decoded = try snapshot.documents.map {
            try UserFactGraphDecoding.decode($0.data(), id: $0.documentID, cipher: cipher)
        }
        return UserFactGraphSnapshot(facts: decoded, isFromCache: snapshot.metadata.isFromCache,
                                     hasPendingWrites: snapshot.metadata.hasPendingWrites,
                                     keyGeneration: generation)
    }

    func save(_ fact: UserFact) async throws {
        guard let uid = auth.currentUserId else { throw UserFactRepositoryError.signedOut }
        guard let cipher = keys.currentCipher else { throw UserFactRepositoryError.keyUnavailable }
        try await facts(uid).document(fact.id).setData(try fact.firestoreData(cipher: cipher))
    }

    func delete(id: String) async throws {
        guard let uid = auth.currentUserId else { throw UserFactRepositoryError.signedOut }
        try await facts(uid).document(id).delete()
    }

    func deleteAll() async throws {
        guard let uid = auth.currentUserId else { throw UserFactRepositoryError.signedOut }
        let docs = try await facts(uid).getDocuments().documents
        // A write batch holds at most 500 operations.
        for start in stride(from: 0, to: docs.count, by: 400) {
            let batch = db.batch()
            for doc in docs[start..<min(start + 400, docs.count)] {
                batch.deleteDocument(doc.reference)
            }
            try await batch.commit()
        }
    }

    func state() async throws -> UserFactExtractionState {
        guard let uid = auth.currentUserId else { return UserFactExtractionState() }
        let snap = try await stateDoc(uid).getDocument()
        return UserFactExtractionState(firestore: snap.data() ?? [:])
    }

    func saveState(_ state: UserFactExtractionState) async throws {
        guard let uid = auth.currentUserId else { throw UserFactRepositoryError.signedOut }
        try await stateDoc(uid).setData(state.firestoreData())
    }

    func saveExtractionProgress(_ state: UserFactExtractionState) async throws {
        guard let uid = auth.currentUserId else { throw UserFactRepositoryError.signedOut }
        // mergeFields, not merge: true. A deep merge would keep map keys the
        // reconciler removed (a pruned entry id), since maps merge key by key.
        let fields = UserFactExtractionState.progressFields
        try await stateDoc(uid).setData(state.firestoreData().filter { fields.contains($0.key) }, mergeFields: fields)
    }
}
