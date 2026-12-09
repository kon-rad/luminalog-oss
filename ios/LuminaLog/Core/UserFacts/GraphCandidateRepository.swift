import CryptoKit
import FirebaseFirestore
import Foundation

/// Suggestions are stored separately from owner facts so older clients cannot
/// erase them by replacing a UserFact metadata blob. Nothing in this repository
/// accepts a suggestion as an identity or relationship decision.
@MainActor
final class GraphCandidateRepository {
    private let auth: AuthService
    private let keys: UserKeyStore
    private let db: Firestore

    init(auth: AuthService, keys: UserKeyStore, db: Firestore = .firestore()) {
        self.auth = auth
        self.keys = keys
        self.db = db
    }

    private struct Session {
        let uid: String
        let generation: UUID
        let key: SymmetricKey
        let cipher: FieldCipher
    }

    private struct Tombstone: Codable {
        let sourceDigest: String
        let sourceGeneration: Int64
    }

    private func session() throws -> Session {
        guard let uid = auth.currentUserId, keys.ownerID == uid,
              let key = keys.currentDataKey, let cipher = keys.currentCipher else {
            throw GraphCandidateError.unavailable
        }
        return Session(uid: uid, generation: keys.generation, key: key, cipher: cipher)
    }

    private func check(_ session: Session) throws {
        guard auth.currentUserId == session.uid, keys.ownerID == session.uid,
              keys.generation == session.generation, keys.currentCipher != nil else {
            throw GraphCandidateError.staleSession
        }
    }

    private func base(_ uid: String) -> DocumentReference {
        db.collection("userFacts").document(uid)
    }

    /// Opaque per-owner identifiers avoid publishing source IDs in Firestore.
    private nonisolated static func opaque(_ value: String, uid: String, key: SymmetricKey) -> String {
        opaqueData(Data(value.utf8), uid: uid, key: key)
    }

    private nonisolated static func opaqueData(_ data: Data, uid: String, key: SymmetricKey) -> String {
        let identifierKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key,
            salt: Data(uid.utf8), info: Data("argo.graph-candidate-identifiers.v1".utf8), outputByteCount: 32)
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: identifierKey)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private func sourceKey(_ sourceID: String, session: Session) -> String {
        Self.sourceKey(sourceID, uid: session.uid, key: session.key)
    }

    private func recordKey(_ sourceKey: String, revision: Int64, sourceDigest: String, sourceGeneration: Int64, session: Session) -> String {
        Self.recordKey(sourceKey, revision: revision, sourceDigest: sourceDigest, sourceGeneration: sourceGeneration, uid: session.uid, key: session.key)
    }

    nonisolated static func sourceKey(_ sourceID: String, uid: String, key: SymmetricKey) -> String {
        opaque("graphCandidates.source.v1|\(uid)|\(sourceID)", uid: uid, key: key)
    }

    nonisolated static func recordKey(_ sourceKey: String, revision: Int64, sourceDigest: String, sourceGeneration: Int64,
                                       uid: String, key: SymmetricKey) -> String {
        opaque("graphCandidates.record.v3|\(sourceKey)|\(revision)|\(sourceDigest)|\(sourceGeneration)", uid: uid, key: key)
    }

    /// Addressing used before candidates bound a source generation. These
    /// records can be authenticated for safe omission, never promoted.
    nonisolated static func legacyRecordKey(_ sourceKey: String, revision: Int64, sourceDigest: String,
                                             uid: String, key: SymmetricKey) -> String {
        opaque("graphCandidates.record.v2|\(sourceKey)|\(revision)|\(sourceDigest)", uid: uid, key: key)
    }

    nonisolated static func indexLocator(_ record: GraphCandidateRecord, documentID: String,
                                         storedSourceKey: String?, uid: String,
                                         key: SymmetricKey) throws -> GraphCandidateLocator? {
        guard GraphCandidateValidator.isCanonicalSource(record.sourceID), record.sourceRevision >= 0,
              GraphCandidateValidator.isDigest(record.sourceDigest), record.version == 1 else {
            throw GraphCandidateError.malformedRecord
        }
        let sourceKey = Self.sourceKey(record.sourceID, uid: uid, key: key)
        guard storedSourceKey == sourceKey else { throw GraphCandidateError.malformedRecord }
        let generation = record.sourceGeneration
        if let generation {
            guard generation > 0, generation <= 9_007_199_254_740_991,
                  documentID == Self.recordKey(sourceKey, revision: record.sourceRevision, sourceDigest: record.sourceDigest,
                                               sourceGeneration: generation, uid: uid, key: key) else {
                throw GraphCandidateError.malformedRecord
            }
        } else {
            guard documentID == Self.legacyRecordKey(sourceKey, revision: record.sourceRevision,
                                                      sourceDigest: record.sourceDigest, uid: uid, key: key) else {
                throw GraphCandidateError.malformedRecord
            }
        }
        // Structural validation only. Source attribution requires a later
        // transactionally verified load. Do not concatenate excerpts: valid
        // overlapping Unicode excerpts can exceed the source's byte budget.
        guard record.mentions.count <= 24, record.relationships.count <= 24 else {
            throw GraphCandidateError.malformedRecord
        }
        func validExcerpt(_ excerpt: String) -> Bool {
            !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && excerpt.count <= 500
        }
        var mentions: [String: GraphCandidateRecord.Mention] = [:]
        for mention in record.mentions {
            guard GraphCandidateValidator.isLocalID(mention.id), mentions[mention.id] == nil,
                  !mention.surface.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  mention.surface.count <= 120, validExcerpt(mention.excerpt),
                  mention.excerpt.contains(mention.surface) else { throw GraphCandidateError.malformedRecord }
            mentions[mention.id] = mention
        }
        for relation in record.relationships {
            guard let subject = mentions[relation.subjectID], let object = mentions[relation.objectID],
                  relation.subjectID != relation.objectID,
                  !relation.predicate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  relation.predicate.count <= 80, validExcerpt(relation.excerpt),
                  relation.excerpt.contains(subject.surface), relation.excerpt.contains(object.surface) else {
                throw GraphCandidateError.malformedRecord
            }
        }
        guard let generation, !record.mentions.isEmpty else { return nil }
        return GraphCandidateLocator(sourceID: record.sourceID, sourceDigest: record.sourceDigest,
                                     revision: record.sourceRevision, sourceGeneration: generation)
    }

    nonisolated static func tombstoneKey(_ sourceKey: String, sourceDigest: String, sourceGeneration: Int64, uid: String, key: SymmetricKey) -> String {
        opaque("graphCandidates.tombstone.v3|\(sourceKey)|\(sourceDigest)|\(sourceGeneration)", uid: uid, key: key)
    }

    /// Length-prefix every component so arbitrary predicates/excerpts cannot
    /// create ambiguous decision keys. IDs contain no plaintext source data.
    nonisolated static func decisionKey(_ purpose: String, parts: [String], uid: String, key: SymmetricKey) -> String {
        var data = Data("argo.graph.owner-decision.v1".utf8)
        for part in [purpose] + parts {
            let bytes = Data(part.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(bytes)
        }
        return opaqueData(data, uid: uid, key: key)
    }

    private func context(_ uid: String, _ documentID: String, kind: String) -> String {
        Self.context(uid, documentID, kind: kind)
    }

    nonisolated static func context(_ uid: String, _ documentID: String, kind: String) -> String {
        "graphCandidates.\(kind).v1|\(uid)|\(documentID)"
    }

    private func encoded<T: Encodable>(_ value: T, cipher: FieldCipher, context: String) throws -> [String: Any] {
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        return try cipher.sealed(json, context)
    }

    private func decoded<T: Decodable>(_ type: T.Type, value: Any?, cipher: FieldCipher, context: String) throws -> T {
        let json = try cipher.opened(value, context)
        return try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    /// Candidate use is limited to directly typed, media-free journal entries
    /// until other source writers have a proven atomic generation contract.
    nonisolated static func requireConfirmedMetadata(isFromCache: Bool, hasPendingWrites: Bool) throws {
        guard !isFromCache, !hasPendingWrites else { throw GraphCandidateError.unavailable }
    }

    private nonisolated static func currentJournal(_ sourceID: String, transaction: Transaction,
                                                    db: Firestore, uid: String, cipher: FieldCipher) throws -> GraphEvidenceSource {
        let reference = try GraphEvidenceReference(sourceID)
        guard reference.kind == .journal else { throw GraphCandidateError.unavailable }
        let document = try transaction.getDocument(db.collection("journals").document(reference.documentID))
        guard !document.metadata.isFromCache, !document.metadata.hasPendingWrites,
              document.exists, let data = document.data(), data["transcriptStatus"] == nil,
              data["handwritingTranscription"] == nil else { throw GraphCandidateError.unavailable }
        if let raw = data["media"] {
            guard let media = raw as? [Any], media.isEmpty else { throw GraphCandidateError.unavailable }
        }
        return try GraphEvidenceDecoding.journal(sourceID: sourceID, documentID: reference.documentID,
                                                 data: data, ownerID: uid, cipher: cipher)
    }

    /// Only the explicit transaction sentinel means no readable candidate.
    /// An unexpected bridge/result shape is corruption, not a missing record.
    static func candidateData(from result: Any?) throws -> [String: Any]? {
        if result is NSNull { return nil }
        guard let data = result as? [String: Any] else { throw GraphCandidateError.malformedRecord }
        return data
    }

    /// The caller revalidates the source against the current authoritative
    /// repository and account on every invocation. These checks are required
    /// before and after network suspension; a cached source alone is not proof
    /// that a deleted or edited source is still eligible.
    func save(_ record: GraphCandidateRecord, source: GraphCandidateSource,
              validateSource: @MainActor () throws -> Void) async throws {
        let session = try session()
        try validateSource()
        try GraphCandidateValidator.validate(record, against: source)
        let sourceKey = sourceKey(source.sourceID, session: session)
        let id = recordKey(sourceKey, revision: source.revision, sourceDigest: source.sourceDigest, sourceGeneration: source.sourceGeneration, session: session)
        let tombstoneID = Self.tombstoneKey(sourceKey, sourceDigest: source.sourceDigest, sourceGeneration: source.sourceGeneration, uid: session.uid, key: session.key)
        let records = base(session.uid).collection("graphCandidates")
        let candidateRef = records.document(id)
        let tombstoneRef = base(session.uid).collection("graphCandidateTombstones").document(tombstoneID)
        let candidateContext = context(session.uid, id, kind: "record")
        let tombstoneContext = context(session.uid, tombstoneID, kind: "tombstone")
        let payload = try encoded(record, cipher: session.cipher, context: candidateContext)
        let cipher = session.cipher
        let uid = session.uid
        let firestore = db
        try check(session)
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let current = try Self.currentJournal(source.sourceID, transaction: transaction,
                                                      db: firestore, uid: uid, cipher: cipher)
                guard current.digest == source.sourceDigest, current.generation == source.sourceGeneration else { throw GraphCandidateError.invalidSource }
                try GraphCandidateValidator.validate(record, against: GraphCandidateSource(sourceID: source.sourceID,
                    revision: source.revision, sourceDigest: current.digest, userPassages: current.passages.map(\.text), sourceGeneration: source.sourceGeneration))
                let tombstone = try transaction.getDocument(tombstoneRef)
                try Self.requireConfirmedMetadata(isFromCache: tombstone.metadata.isFromCache,
                                                  hasPendingWrites: tombstone.metadata.hasPendingWrites)
                if tombstone.exists {
                    let json = try cipher.opened(tombstone.data()?["payload"], tombstoneContext)
                    let deleted = try JSONDecoder().decode(Tombstone.self, from: Data(json.utf8))
                    guard deleted.sourceDigest == source.sourceDigest, deleted.sourceGeneration == source.sourceGeneration else { throw GraphCandidateError.malformedRecord }
                    throw GraphCandidateError.sourceDeleted
                }
                let existing = try transaction.getDocument(candidateRef)
                try Self.requireConfirmedMetadata(isFromCache: existing.metadata.isFromCache,
                                                  hasPendingWrites: existing.metadata.hasPendingWrites)
                if existing.exists {
                    guard existing.data()?["sourceKey"] as? String == sourceKey else { throw GraphCandidateError.malformedRecord }
                    let json = try cipher.opened(existing.data()?["payload"], candidateContext)
                    let previous = try JSONDecoder().decode(GraphCandidateRecord.self, from: Data(json.utf8))
                    guard previous == record else { throw GraphCandidateError.candidateConflict }
                    return nil
                }
                transaction.setData(["sourceKey": sourceKey, "payload": payload], forDocument: candidateRef)
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        try check(session)
        try validateSource()
    }

    /// Returns only candidates for the currently verified source revision.
    /// A stale cached revision is never used to answer a newer source.
    func load(source: GraphCandidateSource,
              validateSource: @MainActor () throws -> Void) async throws -> GraphCandidateRecord? {
        let session = try session()
        try validateSource()
        guard GraphCandidateValidator.isCanonicalSource(source.sourceID), source.revision >= 0,
              source.sourceGeneration > 0, source.sourceGeneration <= 9_007_199_254_740_991,
              GraphCandidateValidator.isDigest(source.sourceDigest) else {
            throw GraphCandidateError.invalidSource
        }
        let sourceKey = sourceKey(source.sourceID, session: session)
        let id = recordKey(sourceKey, revision: source.revision, sourceDigest: source.sourceDigest, sourceGeneration: source.sourceGeneration, session: session)
        let tombstoneID = Self.tombstoneKey(sourceKey, sourceDigest: source.sourceDigest, sourceGeneration: source.sourceGeneration, uid: session.uid, key: session.key)
        let tombstoneRef = base(session.uid).collection("graphCandidateTombstones").document(tombstoneID)
        let ref = base(session.uid).collection("graphCandidates").document(id)
        let cipher = session.cipher
        let uid = session.uid
        let firestore = db
        let tombstoneContext = context(session.uid, tombstoneID, kind: "tombstone")
        // Firestore transactions are server-backed and fail offline. Reading
        // both documents in one transaction prevents a deletion tombstone
        // being missed between two separate cache-capable reads.
        let result = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let current = try Self.currentJournal(source.sourceID, transaction: transaction,
                                                      db: firestore, uid: uid, cipher: cipher)
                guard current.digest == source.sourceDigest, current.generation == source.sourceGeneration else { throw GraphCandidateError.invalidSource }
                let tombstone = try transaction.getDocument(tombstoneRef)
                try Self.requireConfirmedMetadata(isFromCache: tombstone.metadata.isFromCache,
                                                  hasPendingWrites: tombstone.metadata.hasPendingWrites)
                if tombstone.exists {
                    let json = try cipher.opened(tombstone.data()?["payload"], tombstoneContext)
                    let deleted = try JSONDecoder().decode(Tombstone.self, from: Data(json.utf8))
                    guard deleted.sourceDigest == source.sourceDigest, deleted.sourceGeneration == source.sourceGeneration else { throw GraphCandidateError.malformedRecord }
                    return NSNull()
                }
                let candidate = try transaction.getDocument(ref)
                try Self.requireConfirmedMetadata(isFromCache: candidate.metadata.isFromCache,
                                                  hasPendingWrites: candidate.metadata.hasPendingWrites)
                guard candidate.exists, let data = candidate.data() else { return NSNull() }
                return ["record": data, "passages": current.passages.map(\.text)] as [String: Any]
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        try check(session)
        try validateSource()
        guard let data = try Self.candidateData(from: result) else { return nil }
        guard let stored = data["record"] as? [String: Any], stored["sourceKey"] as? String == sourceKey,
              let passages = data["passages"] as? [String] else { throw GraphCandidateError.malformedRecord }
        let record = try decoded(GraphCandidateRecord.self, value: stored["payload"],
                                 cipher: session.cipher, context: context(session.uid, id, kind: "record"))
        try GraphCandidateValidator.validate(record, against: GraphCandidateSource(sourceID: source.sourceID,
            revision: source.revision, sourceDigest: source.sourceDigest, userPassages: passages, sourceGeneration: source.sourceGeneration))
        try GraphCandidateValidator.validate(record, against: source)
        try check(session)
        try validateSource()
        return record
    }

    /// Tombstone one exact source digest, then delete its encrypted records.
    /// Transactions make concurrent writers retry against the tombstone. A
    /// different digest can still be saved even if a timestamp is unchanged.
    /// Must be called by the durable source deletion/edit path, not a local
    /// filtered view. Transactions require network availability.
    func invalidate(source: GraphCandidateSource) async throws {
        let session = try session()
        guard source.revision >= 0, source.sourceGeneration > 0, source.sourceGeneration <= 9_007_199_254_740_991,
              GraphCandidateValidator.isCanonicalSource(source.sourceID),
              GraphCandidateValidator.isDigest(source.sourceDigest) else {
            throw GraphCandidateError.invalidSource
        }
        let sourceKey = sourceKey(source.sourceID, session: session)
        let tombstoneID = Self.tombstoneKey(sourceKey, sourceDigest: source.sourceDigest, sourceGeneration: source.sourceGeneration, uid: session.uid, key: session.key)
        let tombstoneRef = base(session.uid).collection("graphCandidateTombstones").document(tombstoneID)
        let tombstoneContext = context(session.uid, tombstoneID, kind: "tombstone")
        let tombstonePayload = try encoded(Tombstone(sourceDigest: source.sourceDigest, sourceGeneration: source.sourceGeneration), cipher: session.cipher, context: tombstoneContext)
        let cipher = session.cipher
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(tombstoneRef)
                try Self.requireConfirmedMetadata(isFromCache: snapshot.metadata.isFromCache,
                                                  hasPendingWrites: snapshot.metadata.hasPendingWrites)
                if snapshot.exists {
                    let json = try cipher.opened(snapshot.data()?["payload"], tombstoneContext)
                    let existing = try JSONDecoder().decode(Tombstone.self, from: Data(json.utf8))
                    guard existing.sourceDigest == source.sourceDigest, existing.sourceGeneration == source.sourceGeneration else { throw GraphCandidateError.malformedRecord }
                    return nil
                }
                transaction.setData(["payload": tombstonePayload], forDocument: tombstoneRef)
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        try check(session)
        var cursor: QueryDocumentSnapshot?
        var inspected = 0
        while true {
            try check(session)
            var query: Query = base(session.uid).collection("graphCandidates")
                .whereField("sourceKey", isEqualTo: sourceKey).order(by: FieldPath.documentID()).limit(to: 400)
            if let cursor { query = query.start(afterDocument: cursor) }
            let page = try await query.getDocuments(source: .server)
            try check(session)
            guard !page.metadata.isFromCache, !page.metadata.hasPendingWrites,
                  page.documents.allSatisfy({ !$0.metadata.isFromCache && !$0.metadata.hasPendingWrites }) else {
                throw GraphCandidateError.unavailable
            }
            inspected += page.documents.count
            guard inspected <= 5_000 else { throw GraphCandidateError.unavailable }
            var doomed: [DocumentReference] = []
            for document in page.documents {
                let value = try decoded(GraphCandidateRecord.self, value: document.data()["payload"],
                    cipher: session.cipher, context: context(session.uid, document.documentID, kind: "record"))
                guard value.sourceID == source.sourceID else { throw GraphCandidateError.malformedRecord }
                if value.sourceDigest == source.sourceDigest && value.sourceGeneration == source.sourceGeneration { doomed.append(document.reference) }
            }
            let batch = db.batch()
            for reference in doomed { batch.deleteDocument(reference) }
            if !doomed.isEmpty { try await batch.commit() }
            guard page.documents.count == 400, let last = page.documents.last else { break }
            cursor = last
        }
        try check(session)
    }
    /// Listeners must deliver on main for synchronous UI invalidation.
    func observe(onInvalidated: @escaping @Sendable () -> Void) throws -> GraphCandidateObservation {
        let current = try session()
        guard db.settings.dispatchQueue === DispatchQueue.main else { throw GraphCandidateError.unavailable }
        return GraphCandidateObservation(accountID: current.uid, keyGeneration: current.generation,
            candidates: base(current.uid).collection("graphCandidates").limit(to: 1001),
            tombstones: base(current.uid).collection("graphCandidateTombstones").limit(to: 1001),
            onInvalidated: onInvalidated)
    }

    /// Complete bounded double server read. Decrypted locators remain
    /// untrusted until transactionally reloaded against a verified source.
    func confirmedListing(observation: GraphCandidateObservation) async throws -> GraphCandidateListing {
        let current = try session()
        guard observation.accountID == current.uid, observation.keyGeneration == current.generation,
              let epoch = observation.gate.currentEpoch() else { throw GraphCandidateError.unavailable }
        func pass() async throws -> (Data, [GraphCandidateLocator]) {
            let snapshot = try await base(current.uid).collection("graphCandidates")
                .order(by: FieldPath.documentID()).limit(to: 1001).getDocuments(source: .server)
            try check(current)
            guard !snapshot.metadata.isFromCache, !snapshot.metadata.hasPendingWrites,
                  snapshot.documents.count <= 1000, observation.gate.isCurrent(epoch),
                  snapshot.documents.allSatisfy({ !$0.metadata.isFromCache && !$0.metadata.hasPendingWrites }) else {
                throw GraphCandidateError.unavailable
            }
            var bytes = 0
            var locators: [GraphCandidateLocator] = []
            var serialized: [[String: Any]] = []
            for document in snapshot.documents {
                let data = document.data()
                guard let envelope = data["payload"] as? [String: Any], let ciphertext = envelope["ct"] as? String,
                      ciphertext.utf8.count <= 100_000, ciphertext.utf8.count <= 8 * 1024 * 1024 - bytes else {
                    throw GraphCandidateError.malformedRecord
                }
                bytes += ciphertext.utf8.count
                let record = try decoded(GraphCandidateRecord.self, value: envelope, cipher: current.cipher,
                    context: context(current.uid, document.documentID, kind: "record"))
                if let locator = try Self.indexLocator(record, documentID: document.documentID,
                    storedSourceKey: data["sourceKey"] as? String, uid: current.uid, key: current.key) {
                    locators.append(locator)
                }
                serialized.append(["id": document.documentID, "value": data])
            }
            return (try JSONSerialization.data(withJSONObject: serialized, options: [.sortedKeys]), locators)
        }
        let first = try await pass()
        let second = try await pass()
        try check(current)
        guard first.0 == second.0, observation.gate.isCurrent(epoch) else { throw GraphCandidateError.staleSession }
        return GraphCandidateListing(accountID: current.uid, keyGeneration: current.generation, epoch: epoch, locators: second.1)
    }

    func publish(_ listing: GraphCandidateListing, observation: GraphCandidateObservation,
                 apply: (GraphCandidateListing) throws -> Void) throws {
        let current = try session()
        guard current.uid == listing.accountID, current.generation == listing.keyGeneration,
              observation.accountID == current.uid, observation.keyGeneration == current.generation else { throw GraphCandidateError.staleSession }
        try observation.withCurrent(listing.epoch) { try apply(listing) }
    }

}
