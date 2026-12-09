import FirebaseFirestore
import CryptoKit
import Foundation

/// Durable owner-authored records are distinct from model candidate-local IDs.
/// Nothing in this repository turns a candidate into an accepted record.
struct GraphOwnerIdentity: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case person, project, place, event, other }
    let id: UUID
    let kind: Kind
    let name: String
    let aliases: [String]
}

struct GraphOwnerEvidence: Codable, Equatable, Sendable {
    let sourceID: String
    /// Lowercase SHA-256 over a validated, versioned source representation.
    let sourceDigest: String
    let assertionID: String
    let excerpt: String
    /// Absent only on legacy records, which cannot authorize graph use.
    var sourceGeneration: Int64? = nil
    /// Optional v2 identity; absent on legacy evidence.
    var recordedPassageID: String? = nil
    var recordedPassageDigest: String? = nil

    func validateSourceGeneration(_ source: GraphEvidenceSource) throws {
        guard let sourceGeneration, sourceGeneration > 0, source.generation == sourceGeneration else {
            throw GraphEvidenceError.sourceChanged
        }
    }

    func recordedDate(in source: GraphEvidenceSource) throws -> Date? {
        guard let id = recordedPassageID, let digest = recordedPassageDigest else { return nil }
        guard let passage = source.passages.first(where: { $0.id == id }), passage.text.contains(excerpt),
              try source.recordedPassageDigest(id: id) == digest else { throw GraphEvidenceError.invalidEvidence }
        return passage.recordedAt
    }
}

struct GraphOwnerRelationship: Codable, Equatable, Sendable {
    let id: UUID
    let subjectID: UUID
    let subjectRevision: Int64
    let predicate: String
    let objectID: UUID
    let objectRevision: Int64
    let evidence: [GraphOwnerEvidence]
}

struct GraphOwnerNote: Codable, Equatable, Sendable {
    let pageID: UUID
    let markdown: String
}

/// An explicit owner choice of one still-unaccepted, source-bound suggestion.
/// Mention IDs refer only to the selected candidate record, not owner IDs.
struct GraphJournalRelationshipSelection: Sendable {
    let sourceID: String
    let sourceGeneration: Int64
    let candidateRevision: Int64
    let subjectID: String
    let objectID: String
    let predicate: String
    let excerpt: String
}

struct GraphJournalMentionSelection: Sendable {
    let sourceID: String
    let sourceDigest: String
    let sourceGeneration: Int64
    let candidateRevision: Int64
    let mentionID: String
    let ownerIdentityID: UUID
    let ownerIdentityRevision: Int64
}

private struct GraphMentionDecision: Codable, Equatable, Sendable {
    let version: Int
    let candidateID: String
    let candidateContentDigest: String
    let sourceDigest: String
    let mentionID: String
    let ownerIdentityID: UUID
    let ownerIdentityRevision: Int64
    let kind: String
}

private struct GraphRelationDecision: Codable, Equatable {
    let version: Int
    let candidateID: String
    let candidateContentDigest: String
    let relationshipID: UUID
    let subjectID: UUID
    let objectID: UUID
}

struct GraphOwnerValue<Value: Codable & Sendable>: Codable, Sendable {
    let version: Int
    let revision: Int64
    let etag: String
    let prior: String
    /// A nil value is a durable deletion tombstone, not a missing document.
    let value: Value?
}

enum GraphOwnerRepositoryError: Error, Equatable {
    case unavailable
    case staleSession
    case invalidRecord
    case revisionConflict
    case missingIdentity
    case staleSnapshot
    case snapshotTooLarge
}

/// Owner records are synced outside the rebuildable graph index. Updates use a
/// Firestore compare-and-set transaction and encrypted tombstones, so two
/// devices cannot silently overwrite each other's note or identity correction.
/// Source provenance must still be verified by the graph reader against its
/// current, authorized source snapshot before displaying a relationship.
@MainActor
final class GraphOwnerRepository {
    private let auth: AuthService
    private let keys: UserKeyStore
    private let db: Firestore

    init(auth: AuthService, keys: UserKeyStore, db: Firestore = .firestore()) {
        self.auth = auth
        self.keys = keys
        self.db = db
    }

    /// UI consumers requiring synchronous clearing must reject other queues.
    var callbacksOnMainQueue: Bool { db.settings.dispatchQueue === DispatchQueue.main }

    private struct Session {
        let uid: String
        let generation: UUID
        let cipher: FieldCipher
        let key: SymmetricKey
    }

    private func session() throws -> Session {
        guard let uid = auth.currentUserId, keys.ownerID == uid, let cipher = keys.currentCipher,
              let key = keys.currentDataKey else {
            throw GraphOwnerRepositoryError.unavailable
        }
        return Session(uid: uid, generation: keys.generation, cipher: cipher, key: key)
    }

    private func check(_ session: Session) throws {
        guard auth.currentUserId == session.uid, keys.ownerID == session.uid,
              keys.generation == session.generation, keys.currentCipher != nil else {
            throw GraphOwnerRepositoryError.staleSession
        }
    }

    private func collection(_ kind: String, uid: String) -> CollectionReference {
        db.collection("userFacts").document(uid).collection(kind)
    }

    private nonisolated static func id(_ id: UUID) -> String { id.uuidString.lowercased() }
    nonisolated static func context(_ uid: String, _ kind: String, _ id: UUID) -> String {
        "graphOwner.\(kind).v3|\(uid)|\(Self.id(id))"
    }

    nonisolated static func requireConfirmedMetadata(isFromCache: Bool, hasPendingWrites: Bool) throws {
        guard !isFromCache, !hasPendingWrites else { throw GraphOwnerRepositoryError.unavailable }
    }

    nonisolated static func decode<T: Codable & Sendable>(_ type: T.Type, data: [String: Any]?,
                                                       cipher: FieldCipher, context: String) throws -> GraphOwnerValue<T> {
        guard let data, Set(data.keys) == Set(["payload", "etag", "prior"]),
              let prior = data["prior"] as? String,
              prior.isEmpty || UUID(uuidString: prior)?.uuidString.lowercased() == prior,
              let tag = data["etag"] as? String, let tagUUID = UUID(uuidString: tag),
              tagUUID.uuidString.lowercased() == tag else { throw GraphOwnerRepositoryError.invalidRecord }
        let json = try cipher.opened(data["payload"], "\(context)|\(tag)|\(prior)")
        let value = try JSONDecoder().decode(GraphOwnerValue<T>.self, from: Data(json.utf8))
        guard value.version == 3, value.revision > 0, value.etag == tag, value.prior == prior else {
            throw GraphOwnerRepositoryError.invalidRecord
        }
        return value
    }

    private struct CandidateTombstone: Decodable { let sourceDigest: String; let sourceGeneration: Int64? }

    private nonisolated static func journalCandidate(sourceID: String, sourceDigest: String, sourceGeneration: Int64, revision: Int64,
        transaction: Transaction, db: Firestore, uid: String, key: SymmetricKey, cipher: FieldCipher
    ) throws -> (id: String, record: GraphCandidateRecord) {
        let reference = try GraphEvidenceReference(sourceID)
        guard reference.kind == .journal, revision >= 0 else { throw GraphOwnerRepositoryError.invalidRecord }
        let journal = try transaction.getDocument(db.collection("journals").document(reference.documentID))
        try requireConfirmedMetadata(isFromCache: journal.metadata.isFromCache,
                                     hasPendingWrites: journal.metadata.hasPendingWrites)
        guard journal.exists, let journalData = journal.data(), journalData["transcriptStatus"] == nil,
              journalData["handwritingTranscription"] == nil else { throw GraphOwnerRepositoryError.unavailable }
        if let rawMedia = journalData["media"] {
            guard let media = rawMedia as? [Any], media.isEmpty else { throw GraphOwnerRepositoryError.unavailable }
        }
        let source = try GraphEvidenceDecoding.journal(sourceID: sourceID, documentID: reference.documentID,
                                                       data: journalData, ownerID: uid, cipher: cipher)
        guard source.digest == sourceDigest, source.generation == sourceGeneration else { throw GraphOwnerRepositoryError.staleSnapshot }
        let incarnation = try GraphEvidenceGeneration.requiredIncarnation(journalData)
        let registry = try transaction.getDocument(
            GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: reference.documentID)
        )
        try requireConfirmedMetadata(isFromCache: registry.metadata.isFromCache,
                                     hasPendingWrites: registry.metadata.hasPendingWrites)
        guard registry.exists, let registryData = registry.data() else { throw GraphOwnerRepositoryError.unavailable }
        do {
            try GraphEvidenceGeneration.validateRegistry(registryData, expectedIncarnation: incarnation,
                                                         expectedGeneration: sourceGeneration)
        } catch GraphEvidenceError.sourceChanged {
            throw GraphOwnerRepositoryError.staleSnapshot
        } catch {
            throw GraphOwnerRepositoryError.unavailable
        }
        let sourceKey = GraphCandidateRepository.sourceKey(sourceID, uid: uid, key: key)
        let candidateID = GraphCandidateRepository.recordKey(sourceKey, revision: revision,
            sourceDigest: sourceDigest, sourceGeneration: sourceGeneration, uid: uid, key: key)
        let tombstoneID = GraphCandidateRepository.tombstoneKey(sourceKey, sourceDigest: sourceDigest, sourceGeneration: sourceGeneration, uid: uid, key: key)
        let root = db.collection("userFacts").document(uid)
        let tombstone = try transaction.getDocument(root.collection("graphCandidateTombstones").document(tombstoneID))
        try requireConfirmedMetadata(isFromCache: tombstone.metadata.isFromCache,
                                     hasPendingWrites: tombstone.metadata.hasPendingWrites)
        if tombstone.exists {
            let json = try cipher.opened(tombstone.data()?["payload"],
                GraphCandidateRepository.context(uid, tombstoneID, kind: "tombstone"))
            let marker = try JSONDecoder().decode(CandidateTombstone.self, from: Data(json.utf8))
            guard marker.sourceDigest == sourceDigest, marker.sourceGeneration == sourceGeneration else { throw GraphCandidateError.malformedRecord }
            throw GraphCandidateError.sourceDeleted
        }
        let candidate = try transaction.getDocument(root.collection("graphCandidates").document(candidateID))
        try requireConfirmedMetadata(isFromCache: candidate.metadata.isFromCache,
                                     hasPendingWrites: candidate.metadata.hasPendingWrites)
        guard candidate.exists, let data = candidate.data(), data["sourceKey"] as? String == sourceKey else {
            throw GraphOwnerRepositoryError.unavailable
        }
        let json = try cipher.opened(data["payload"], GraphCandidateRepository.context(uid, candidateID, kind: "record"))
        let record = try JSONDecoder().decode(GraphCandidateRecord.self, from: Data(json.utf8))
        try GraphCandidateValidator.validate(record, against: GraphCandidateSource(sourceID: sourceID,
            revision: revision, sourceDigest: sourceDigest, userPassages: source.passages.map(\.text), sourceGeneration: sourceGeneration))
        return (candidateID, record)
    }

    private nonisolated static func decisionContext(_ uid: String, _ kind: String, _ id: String) -> String {
        "graphOwner.\(kind).v1|\(uid)|\(id)"
    }

    private nonisolated static func candidateContentDigest(_ record: GraphCandidateRecord) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return SHA256.hash(data: try encoder.encode(record)).map { String(format: "%02x", $0) }.joined()
    }

    /// Explicitly record the owner's choice for one candidate-local mention.
    /// The immutable decision is scoped to this exact encrypted candidate; a
    /// different mapping requires a future explicit correction workflow.
    func acceptJournalMention(_ selection: GraphJournalMentionSelection, expectedDecisionRevision: Int64? = nil) async throws {
        let current = try session()
        guard selection.ownerIdentityRevision > 0, selection.candidateRevision >= 0,
              GraphCandidateValidator.isDigest(selection.sourceDigest) else { throw GraphOwnerRepositoryError.invalidRecord }
        let uid = current.uid, key = current.key, cipher = current.cipher, firestore = db
        let sourceKey = GraphCandidateRepository.sourceKey(selection.sourceID, uid: uid, key: key)
        let candidateID = GraphCandidateRepository.recordKey(sourceKey, revision: selection.candidateRevision,
            sourceDigest: selection.sourceDigest, sourceGeneration: selection.sourceGeneration, uid: uid, key: key)
        let decisionID = GraphCandidateRepository.decisionKey("mention", parts: [candidateID, selection.mentionID], uid: uid, key: key)
        let root = firestore.collection("userFacts").document(uid)
        let decisionRef = root.collection("graphOwnerMentionDecisions").document(decisionID)
        let identityRef = root.collection("graphOwnerIdentities").document(Self.id(selection.ownerIdentityID))
        try check(current)
        _ = try await firestore.runTransaction { transaction, errorPointer -> Any? in
            do {
                let candidate = try Self.journalCandidate(sourceID: selection.sourceID, sourceDigest: selection.sourceDigest, sourceGeneration: selection.sourceGeneration,
                    revision: selection.candidateRevision, transaction: transaction, db: firestore, uid: uid, key: key, cipher: cipher)
                guard candidate.id == candidateID,
                      let mention = candidate.record.mentions.first(where: { $0.id == selection.mentionID }) else {
                    throw GraphOwnerRepositoryError.staleSnapshot
                }
                let identitySnapshot = try transaction.getDocument(identityRef)
                try Self.requireConfirmedMetadata(isFromCache: identitySnapshot.metadata.isFromCache,
                                                  hasPendingWrites: identitySnapshot.metadata.hasPendingWrites)
                guard identitySnapshot.exists else { throw GraphOwnerRepositoryError.missingIdentity }
                let identity = try Self.decode(GraphOwnerIdentity.self, data: identitySnapshot.data(), cipher: cipher,
                    context: Self.context(uid, "graphOwnerIdentities", selection.ownerIdentityID))
                guard identity.revision == selection.ownerIdentityRevision,
                      let value = identity.value, value.id == selection.ownerIdentityID,
                      value.kind.rawValue == mention.kind.rawValue else { throw GraphOwnerRepositoryError.missingIdentity }
                let decision = GraphMentionDecision(version: 1, candidateID: candidateID,
                    candidateContentDigest: try Self.candidateContentDigest(candidate.record), sourceDigest: selection.sourceDigest, mentionID: selection.mentionID,
                    ownerIdentityID: selection.ownerIdentityID, ownerIdentityRevision: selection.ownerIdentityRevision,
                    kind: mention.kind.rawValue)
                let existing = try transaction.getDocument(decisionRef)
                try Self.requireConfirmedMetadata(isFromCache: existing.metadata.isFromCache,
                                                  hasPendingWrites: existing.metadata.hasPendingWrites)
                let context = Self.decisionContext(uid, "mention", decisionID)
                var prior = ""
                var revision: Int64 = 1
                if existing.exists {
                    let previous = try Self.decode(GraphMentionDecision.self, data: existing.data(), cipher: cipher, context: context)
                    guard let old = previous.value, expectedDecisionRevision == nil || expectedDecisionRevision == previous.revision else {
                        throw GraphOwnerRepositoryError.revisionConflict
                    }
                    if old == decision { return nil }
                    guard expectedDecisionRevision == previous.revision, previous.revision < Int64.max,
                          old.candidateID == decision.candidateID, old.candidateContentDigest == decision.candidateContentDigest,
                          old.sourceDigest == decision.sourceDigest, old.mentionID == decision.mentionID,
                          old.ownerIdentityID == decision.ownerIdentityID, old.kind == decision.kind else {
                        throw GraphOwnerRepositoryError.revisionConflict
                    }
                    prior = previous.etag
                    revision = previous.revision + 1
                } else if expectedDecisionRevision != nil { throw GraphOwnerRepositoryError.revisionConflict }
                let tag = UUID().uuidString.lowercased()
                let envelope = GraphOwnerValue(version: 3, revision: revision, etag: tag, prior: prior, value: decision)
                let json = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
                transaction.setData(["payload": try cipher.sealed(json, "\(context)|\(tag)|\(prior)"),
                                     "etag": tag, "prior": prior], forDocument: decisionRef)
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        try check(current)
    }

    /// Creates the owner-chosen identity and its mention mapping together.
    /// A journal edit, candidate tombstone or competing decision conflicts in
    /// this transaction. Account/consent revocation is not a Firestore commit
    /// precondition; release remains gated until that fence exists.
    func createIdentityAndAcceptJournalMention(_ identity: GraphOwnerIdentity,
                                               selection: GraphJournalMentionSelection) async throws {
        let current = try session()
        guard identity.id == selection.ownerIdentityID, selection.ownerIdentityRevision == 1,
              selection.candidateRevision >= 0, GraphCandidateValidator.isDigest(selection.sourceDigest),
              Self.validIdentity(identity) else { throw GraphOwnerRepositoryError.invalidRecord }
        let uid = current.uid, key = current.key, cipher = current.cipher, firestore = db
        let sourceKey = GraphCandidateRepository.sourceKey(selection.sourceID, uid: uid, key: key)
        let candidateID = GraphCandidateRepository.recordKey(sourceKey, revision: selection.candidateRevision,
            sourceDigest: selection.sourceDigest, sourceGeneration: selection.sourceGeneration, uid: uid, key: key)
        let decisionID = GraphCandidateRepository.decisionKey("mention", parts: [candidateID, selection.mentionID], uid: uid, key: key)
        let root = firestore.collection("userFacts").document(uid)
        let identityRef = root.collection("graphOwnerIdentities").document(Self.id(identity.id))
        let decisionRef = root.collection("graphOwnerMentionDecisions").document(decisionID)
        try check(current)
        _ = try await firestore.runTransaction { transaction, errorPointer -> Any? in
            do {
                let candidate = try Self.journalCandidate(sourceID: selection.sourceID, sourceDigest: selection.sourceDigest, sourceGeneration: selection.sourceGeneration,
                    revision: selection.candidateRevision, transaction: transaction, db: firestore, uid: uid, key: key, cipher: cipher)
                guard candidate.id == candidateID,
                      let mention = candidate.record.mentions.first(where: { $0.id == selection.mentionID }),
                      mention.kind.rawValue == identity.kind.rawValue else { throw GraphOwnerRepositoryError.staleSnapshot }
                let identitySnapshot = try transaction.getDocument(identityRef)
                let decisionSnapshot = try transaction.getDocument(decisionRef)
                try Self.requireConfirmedMetadata(isFromCache: identitySnapshot.metadata.isFromCache,
                                                  hasPendingWrites: identitySnapshot.metadata.hasPendingWrites)
                try Self.requireConfirmedMetadata(isFromCache: decisionSnapshot.metadata.isFromCache,
                                                  hasPendingWrites: decisionSnapshot.metadata.hasPendingWrites)
                let decision = GraphMentionDecision(version: 1, candidateID: candidateID,
                    candidateContentDigest: try Self.candidateContentDigest(candidate.record), sourceDigest: selection.sourceDigest,
                    mentionID: selection.mentionID, ownerIdentityID: identity.id, ownerIdentityRevision: 1, kind: identity.kind.rawValue)
                let decisionContext = Self.decisionContext(uid, "mention", decisionID)
                let identityContext = Self.context(uid, "graphOwnerIdentities", identity.id)
                if identitySnapshot.exists || decisionSnapshot.exists {
                    guard identitySnapshot.exists, decisionSnapshot.exists else { throw GraphOwnerRepositoryError.revisionConflict }
                    let previousIdentity = try Self.decode(GraphOwnerIdentity.self, data: identitySnapshot.data(), cipher: cipher, context: identityContext)
                    let previousDecision = try Self.decode(GraphMentionDecision.self, data: decisionSnapshot.data(), cipher: cipher, context: decisionContext)
                    guard previousIdentity.revision == 1, previousIdentity.value == identity,
                          previousDecision.revision == 1, previousDecision.value == decision else { throw GraphOwnerRepositoryError.revisionConflict }
                    return nil
                }
                let identityTag = UUID().uuidString.lowercased(), decisionTag = UUID().uuidString.lowercased()
                let identityEnvelope = GraphOwnerValue(version: 3, revision: 1, etag: identityTag, prior: "", value: identity)
                let decisionEnvelope = GraphOwnerValue(version: 3, revision: 1, etag: decisionTag, prior: "", value: decision)
                let identityJSON = String(decoding: try JSONEncoder().encode(identityEnvelope), as: UTF8.self)
                let decisionJSON = String(decoding: try JSONEncoder().encode(decisionEnvelope), as: UTF8.self)
                transaction.setData(["payload": try cipher.sealed(identityJSON, "\(identityContext)|\(identityTag)|"),
                                     "etag": identityTag, "prior": ""], forDocument: identityRef)
                transaction.setData(["payload": try cipher.sealed(decisionJSON, "\(decisionContext)|\(decisionTag)|"),
                                     "etag": decisionTag, "prior": ""], forDocument: decisionRef)
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        try check(current)
    }

    /// Provenance is checked in the same transaction as the owner write. Only
    /// plain typed journal entries without media/transcription are eligible.
    private nonisolated static func validateJournalAcceptance(
        _ relation: GraphOwnerRelationship, selection: GraphJournalRelationshipSelection,
        transaction: Transaction, db: Firestore, uid: String, key: SymmetricKey, cipher: FieldCipher
    ) throws -> (DocumentReference, [String: Any]?) {
        let selected = try GraphEvidenceReference(selection.sourceID)
        guard selected.kind == .journal, selection.sourceGeneration > 0, selection.candidateRevision >= 0,
              relation.predicate == selection.predicate,
              relation.evidence.contains(where: { $0.sourceID == selection.sourceID && $0.excerpt == selection.excerpt }) else {
            throw GraphOwnerRepositoryError.invalidRecord
        }
        var sources: [String: GraphEvidenceSource] = [:]
        for evidence in relation.evidence {
            let reference = try GraphEvidenceReference(evidence.sourceID)
            guard reference.kind == .journal else { throw GraphOwnerRepositoryError.invalidRecord }
            let journal = try transaction.getDocument(db.collection("journals").document(reference.documentID))
            try requireConfirmedMetadata(isFromCache: journal.metadata.isFromCache,
                                         hasPendingWrites: journal.metadata.hasPendingWrites)
            guard journal.exists, let data = journal.data(), data["transcriptStatus"] == nil,
                  data["handwritingTranscription"] == nil else { throw GraphOwnerRepositoryError.unavailable }
            if let rawMedia = data["media"] {
                guard let media = rawMedia as? [Any], media.isEmpty else { throw GraphOwnerRepositoryError.unavailable }
            }
            let source = try GraphEvidenceDecoding.journal(sourceID: evidence.sourceID,
                documentID: reference.documentID, data: data, ownerID: uid, cipher: cipher)
            guard source.digest == evidence.sourceDigest, source.generation == evidence.sourceGeneration,
                  source.containsUserExcerpt(evidence.excerpt) else {
                throw GraphOwnerRepositoryError.staleSnapshot
            }
            let incarnation = try GraphEvidenceGeneration.requiredIncarnation(data)
            let registry = try transaction.getDocument(
                GraphSourceRegistry.journalDocument(db: db, uid: uid, journalId: reference.documentID)
            )
            try requireConfirmedMetadata(isFromCache: registry.metadata.isFromCache,
                                         hasPendingWrites: registry.metadata.hasPendingWrites)
            guard registry.exists, let registryData = registry.data() else { throw GraphOwnerRepositoryError.unavailable }
            do {
                try GraphEvidenceGeneration.validateRegistry(registryData, expectedIncarnation: incarnation,
                                                             expectedGeneration: evidence.sourceGeneration ?? 0)
            } catch GraphEvidenceError.sourceChanged {
                throw GraphOwnerRepositoryError.staleSnapshot
            } catch {
                throw GraphOwnerRepositoryError.unavailable
            }
            _ = try evidence.recordedDate(in: source)
            let factRef = db.collection("userFacts").document(uid).collection("facts").document(evidence.assertionID)
            let factSnapshot = try transaction.getDocument(factRef)
            try requireConfirmedMetadata(isFromCache: factSnapshot.metadata.isFromCache,
                                         hasPendingWrites: factSnapshot.metadata.hasPendingWrites)
            guard factSnapshot.exists, let factData = factSnapshot.data() else { throw GraphOwnerRepositoryError.unavailable }
            let fact = try UserFactGraphDecoding.decode(factData, id: evidence.assertionID, cipher: cipher)
            try GraphAssertionEvidenceRules.validate(fact, assertionID: evidence.assertionID, sourceID: evidence.sourceID)
            sources[evidence.sourceID] = source
        }
        guard let selectedSource = sources[selection.sourceID] else { throw GraphOwnerRepositoryError.invalidRecord }
        let candidate = try journalCandidate(sourceID: selection.sourceID, sourceDigest: selectedSource.digest, sourceGeneration: selection.sourceGeneration,
            revision: selection.candidateRevision, transaction: transaction, db: db, uid: uid, key: key, cipher: cipher)
        let record = candidate.record
        guard record.relationships.contains(where: {
            $0.status == .suggested && $0.subjectID == selection.subjectID && $0.objectID == selection.objectID
                && $0.predicate == selection.predicate && $0.excerpt == selection.excerpt
        }) else { throw GraphOwnerRepositoryError.staleSnapshot }
        let root = db.collection("userFacts").document(uid)
        for (mentionID, ownerID, revision) in [(selection.subjectID, relation.subjectID, relation.subjectRevision),
                                               (selection.objectID, relation.objectID, relation.objectRevision)] {
            guard let mention = record.mentions.first(where: { $0.id == mentionID }) else {
                throw GraphOwnerRepositoryError.invalidRecord
            }
            let decisionID = GraphCandidateRepository.decisionKey("mention", parts: [candidate.id, mentionID], uid: uid, key: key)
            let decisionDoc = try transaction.getDocument(root.collection("graphOwnerMentionDecisions").document(decisionID))
            try requireConfirmedMetadata(isFromCache: decisionDoc.metadata.isFromCache,
                                         hasPendingWrites: decisionDoc.metadata.hasPendingWrites)
            guard decisionDoc.exists else { throw GraphOwnerRepositoryError.unavailable }
            let envelope = try decode(GraphMentionDecision.self, data: decisionDoc.data(), cipher: cipher, context: decisionContext(uid, "mention", decisionID))
            guard let decision = envelope.value else { throw GraphOwnerRepositoryError.staleSnapshot }
            guard decision.version == 1, decision.candidateID == candidate.id, decision.candidateContentDigest == (try candidateContentDigest(record)), decision.sourceDigest == selectedSource.digest,
                  decision.mentionID == mentionID, decision.ownerIdentityID == ownerID,
                  decision.ownerIdentityRevision == revision, decision.kind == mention.kind.rawValue else {
                throw GraphOwnerRepositoryError.staleSnapshot
            }
            let ownerDoc = try transaction.getDocument(root.collection("graphOwnerIdentities").document(id(ownerID)))
            try requireConfirmedMetadata(isFromCache: ownerDoc.metadata.isFromCache,
                                         hasPendingWrites: ownerDoc.metadata.hasPendingWrites)
            guard ownerDoc.exists else { throw GraphOwnerRepositoryError.missingIdentity }
            let owner = try decode(GraphOwnerIdentity.self, data: ownerDoc.data(), cipher: cipher,
                                   context: context(uid, "graphOwnerIdentities", ownerID))
            guard owner.revision == revision, owner.value?.id == ownerID,
                  owner.value?.kind.rawValue == mention.kind.rawValue else { throw GraphOwnerRepositoryError.missingIdentity }
        }
        let markerID = GraphCandidateRepository.decisionKey("relation", parts: [candidate.id, selection.subjectID,
            selection.objectID, selection.predicate, selection.excerpt], uid: uid, key: key)
        let markerRef = root.collection("graphOwnerRelationDecisions").document(markerID)
        let marker = try transaction.getDocument(markerRef)
        try requireConfirmedMetadata(isFromCache: marker.metadata.isFromCache, hasPendingWrites: marker.metadata.hasPendingWrites)
        let decision = GraphRelationDecision(version: 1, candidateID: candidate.id, candidateContentDigest: try candidateContentDigest(record), relationshipID: relation.id,
                                             subjectID: relation.subjectID, objectID: relation.objectID)
        if marker.exists {
            let json = try cipher.opened(marker.data()?["payload"], decisionContext(uid, "relation", markerID))
            let previous = try JSONDecoder().decode(GraphRelationDecision.self, from: Data(json.utf8))
            guard previous == decision else { throw GraphOwnerRepositoryError.revisionConflict }
            return (markerRef, nil)
        }
        let json = String(decoding: try JSONEncoder().encode(decision), as: UTF8.self)
        return (markerRef, ["payload": try cipher.sealed(json, decisionContext(uid, "relation", markerID))])
    }

    /// `expectedRevision == nil` creates only if no record or tombstone exists.
    /// On edits and restores it must match the last observed revision exactly.
    private func write<T: Codable & Sendable>(_ value: T?, id: UUID, kind: String,
                                               expectedRevision: Int64?,
                                               identityRevisions: [(UUID, Int64)] = [],
                                               journalSelection: GraphJournalRelationshipSelection? = nil) async throws -> Int64 {
        let session = try session()
        if kind == "graphOwnerRelationships", value != nil, journalSelection == nil {
            throw GraphOwnerRepositoryError.unavailable
        }
        guard expectedRevision == nil || (expectedRevision! > 0 && expectedRevision! < Int64.max) else {
            throw GraphOwnerRepositoryError.invalidRecord
        }
        let revision = (expectedRevision ?? 0) + 1
        let tag = UUID().uuidString.lowercased()
        let target = collection(kind, uid: session.uid).document(Self.id(id))
        let identityRefs = identityRevisions.map { identity, revision in
            (identity, revision, collection("graphOwnerIdentities", uid: session.uid).document(Self.id(identity)))
        }
        let uid = session.uid
        let cipher = session.cipher
        let key = session.key
        let firestore = db
        try check(session)
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(target)
                try Self.requireConfirmedMetadata(isFromCache: snapshot.metadata.isFromCache,
                                                  hasPendingWrites: snapshot.metadata.hasPendingWrites)
                var prior = ""
                if snapshot.exists {
                    let current = try Self.decode(T.self, data: snapshot.data(), cipher: cipher,
                                                  context: Self.context(uid, kind, id))
                    guard current.revision == expectedRevision else { throw GraphOwnerRepositoryError.revisionConflict }
                    prior = current.etag
                } else if expectedRevision != nil {
                    throw GraphOwnerRepositoryError.revisionConflict
                }
                for (identity, expected, reference) in identityRefs {
                    let identitySnapshot = try transaction.getDocument(reference)
                    try Self.requireConfirmedMetadata(isFromCache: identitySnapshot.metadata.isFromCache,
                                                      hasPendingWrites: identitySnapshot.metadata.hasPendingWrites)
                    guard identitySnapshot.exists else { throw GraphOwnerRepositoryError.missingIdentity }
                    let owner = try Self.decode(GraphOwnerIdentity.self, data: identitySnapshot.data(), cipher: cipher,
                                                context: Self.context(uid, "graphOwnerIdentities", identity))
                    guard let identityValue = owner.value, identityValue.id == identity, owner.revision == expected else {
                        throw GraphOwnerRepositoryError.missingIdentity
                    }
                }
                var relationDecision: (DocumentReference, [String: Any]?)?
                if let selection = journalSelection {
                    guard let relation = value as? GraphOwnerRelationship else {
                        throw GraphOwnerRepositoryError.invalidRecord
                    }
                    relationDecision = try Self.validateJournalAcceptance(relation, selection: selection,
                        transaction: transaction, db: firestore, uid: uid, key: key, cipher: cipher)
                }
                // Bind both the new token and the exact prior token into the
                // ciphertext. Rewriting `prior` on an old payload must fail
                // decryption even if a rules-level comparison would accept it.
                let envelope = GraphOwnerValue(version: 3, revision: revision, etag: tag, prior: prior, value: value)
                let json = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
                let payload = try cipher.sealed(json, "\(Self.context(uid, kind, id))|\(tag)|\(prior)")
                if kind != "graphOwnerNotes", ((payload["ct"] as? String)?.utf8.count ?? Int.max) > 100_000 {
                    throw GraphOwnerRepositoryError.invalidRecord
                }
                if let (reference, decisionPayload) = relationDecision, let decisionPayload {
                    transaction.setData(decisionPayload, forDocument: reference)
                }
                transaction.setData(["payload": payload, "etag": tag, "prior": prior], forDocument: target)
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        try check(session)
        return revision
    }

    private func read<T: Codable & Sendable>(_ type: T.Type, id: UUID, kind: String,
                                              serverRequired: Bool = false) async throws -> GraphOwnerValue<T>? {
        let session = try session()
        let snapshot = try await collection(kind, uid: session.uid).document(Self.id(id))
            .getDocument(source: serverRequired ? .server : .default)
        try check(session)
        if serverRequired && (snapshot.metadata.isFromCache || snapshot.metadata.hasPendingWrites) {
            throw GraphOwnerRepositoryError.unavailable
        }
        guard snapshot.exists else { return nil }
        return try Self.decode(T.self, data: snapshot.data(), cipher: session.cipher,
                               context: Self.context(session.uid, kind, id))
    }

    func identity(id: UUID) async throws -> GraphOwnerValue<GraphOwnerIdentity>? {
        let result = try await read(GraphOwnerIdentity.self, id: id, kind: "graphOwnerIdentities", serverRequired: true)
        if let identity = result?.value {
            guard identity.id == id, Self.validIdentity(identity) else { throw GraphOwnerRepositoryError.invalidRecord }
        }
        return result
    }

    func saveIdentity(_ identity: GraphOwnerIdentity, expectedRevision: Int64?) async throws -> Int64 {
        guard Self.validIdentity(identity) else { throw GraphOwnerRepositoryError.invalidRecord }
        return try await write(identity, id: identity.id, kind: "graphOwnerIdentities", expectedRevision: expectedRevision)
    }

    func deleteIdentity(id: UUID, expectedRevision: Int64) async throws -> Int64 {
        try await write(nil as GraphOwnerIdentity?, id: id, kind: "graphOwnerIdentities", expectedRevision: expectedRevision)
    }

    /// Callers must validate each source digest/excerpt against the current
    /// readable evidence before this value can be shown or used for recall.
    func relationship(id: UUID, validateEvidence: @MainActor (GraphOwnerRelationship) async throws -> Void) async throws -> GraphOwnerValue<GraphOwnerRelationship>? {
        let session = try session()
        guard let first = try await readRelationship(id: id, session: session) else { return nil }
        if let value = first.value {
            guard value.id == id, Self.validRelationship(value) else { throw GraphOwnerRepositoryError.invalidRecord }
            try await validateEvidence(value)
            try check(session)
        }
        // Evidence verification suspends; repeat the endpoint check afterwards.
        guard let second = try await readRelationship(id: id, session: session),
              first.revision == second.revision, first.etag == second.etag else {
            throw GraphOwnerRepositoryError.staleSnapshot
        }
        try check(session)
        return second
    }

    private func readRelationship(id: UUID, session: Session) async throws -> GraphOwnerValue<GraphOwnerRelationship>? {
        let uid = session.uid
        let cipher = session.cipher
        let target = collection("graphOwnerRelationships", uid: uid).document(Self.id(id))
        let identities = collection("graphOwnerIdentities", uid: uid)
        // All three documents are read from one server transaction, so an
        // endpoint edit/deletion cannot race the relationship lookup.
        let raw = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(target)
                guard !snapshot.metadata.isFromCache, !snapshot.metadata.hasPendingWrites else {
                    throw GraphOwnerRepositoryError.unavailable
                }
                guard snapshot.exists, let data = snapshot.data() else { return NSNull() }
                let record = try Self.decode(GraphOwnerRelationship.self, data: data, cipher: cipher,
                                             context: Self.context(uid, "graphOwnerRelationships", id))
                if let relation = record.value {
                    guard relation.id == id, relation.subjectID != relation.objectID,
                          relation.subjectRevision > 0, relation.objectRevision > 0 else {
                        throw GraphOwnerRepositoryError.invalidRecord
                    }
                    for (endpoint, expected) in [(relation.subjectID, relation.subjectRevision),
                                                  (relation.objectID, relation.objectRevision)] {
                        let identity = try transaction.getDocument(identities.document(Self.id(endpoint)))
                        guard identity.exists, !identity.metadata.isFromCache, !identity.metadata.hasPendingWrites else {
                            throw GraphOwnerRepositoryError.missingIdentity
                        }
                        let owner = try Self.decode(GraphOwnerIdentity.self, data: identity.data(), cipher: cipher,
                                                    context: Self.context(uid, "graphOwnerIdentities", endpoint))
                        guard owner.revision == expected, owner.value?.id == endpoint else {
                            throw GraphOwnerRepositoryError.missingIdentity
                        }
                    }
                }
                return data
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        try check(session)
        if raw is NSNull { return nil }
        guard let data = raw as? [String: Any] else { throw GraphOwnerRepositoryError.invalidRecord }
        return try Self.decode(GraphOwnerRelationship.self, data: data, cipher: cipher,
                               context: Self.context(uid, "graphOwnerRelationships", id))
    }

    /// Invoked only for an explicit owner action, never directly from model output.
    func saveRelationship(_ relation: GraphOwnerRelationship, expectedRevision: Int64?,
                          journalSelection: GraphJournalRelationshipSelection,
                          validateEvidence: @MainActor (GraphOwnerRelationship) async throws -> Void) async throws -> Int64 {
        let session = try session()
        guard relation.subjectID != relation.objectID, relation.subjectRevision > 0, relation.objectRevision > 0,
              !relation.predicate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              relation.predicate.utf8.count <= 512, !relation.evidence.isEmpty, relation.evidence.count <= 24,
              relation.evidence.allSatisfy(Self.validEvidence) else { throw GraphOwnerRepositoryError.invalidRecord }
        try await validateEvidence(relation)
        try check(session)
        let revision = try await write(relation, id: relation.id, kind: "graphOwnerRelationships", expectedRevision: expectedRevision,
                                       identityRevisions: [(relation.subjectID, relation.subjectRevision),
                                                           (relation.objectID, relation.objectRevision)],
                                       journalSelection: journalSelection)
        try check(session)
        try await validateEvidence(relation)
        try check(session)
        guard let confirmed = try await readRelationship(id: relation.id, session: session),
              confirmed.revision == revision, confirmed.value == relation else {
            throw GraphOwnerRepositoryError.staleSnapshot
        }
        try check(session)
        return revision
    }

    func deleteRelationship(id: UUID, expectedRevision: Int64) async throws -> Int64 {
        try await write(nil as GraphOwnerRelationship?, id: id, kind: "graphOwnerRelationships", expectedRevision: expectedRevision)
    }

    func note(pageID: UUID) async throws -> GraphOwnerValue<GraphOwnerNote>? {
        let result = try await read(GraphOwnerNote.self, id: pageID, kind: "graphOwnerNotes", serverRequired: true)
        guard result?.value == nil || result?.value?.pageID == pageID else { throw GraphOwnerRepositoryError.invalidRecord }
        return result
    }

    func saveNote(_ note: GraphOwnerNote, expectedRevision: Int64?) async throws -> Int64 {
        guard note.markdown.utf8.count <= 64_000 else { throw GraphOwnerRepositoryError.invalidRecord }
        return try await write(note, id: note.pageID, kind: "graphOwnerNotes", expectedRevision: expectedRevision)
    }

    func deleteNote(pageID: UUID, expectedRevision: Int64) async throws -> Int64 {
        try await write(nil as GraphOwnerNote?, id: pageID, kind: "graphOwnerNotes", expectedRevision: expectedRevision)
    }

    /// Register before obtaining a graph snapshot. The callback runs on the
    /// SDK callback queue and must synchronously invalidate any publication
    /// gate; UI state must additionally be cleared on the main actor.
    func observe(onInvalidated: @escaping @Sendable () -> Void) throws -> GraphOwnerObservation {
        let current = try session()
        return GraphOwnerObservation(accountID: current.uid, keyGeneration: current.generation,
            identities: collection("graphOwnerIdentities", uid: current.uid).limit(to: 1_001),
            relationships: collection("graphOwnerRelationships", uid: current.uid).limit(to: 1_001),
            notes: collection("graphOwnerNotes", uid: current.uid).limit(to: 1_001),
            onInvalidated: onInvalidated)
    }

    private struct SnapshotPass: Codable {
        let identities: [GraphOwnerEntry<GraphOwnerIdentity>]
        let relationships: [GraphOwnerEntry<GraphOwnerRelationship>]
        let notes: [GraphOwnerEntry<GraphOwnerNote>]
    }

    /// Reads complete owner collections twice from the server. Any cache,
    /// pending mutation, malformed record, concurrent observed change, or
    /// disagreement between passes fails closed instead of returning a partial
    /// or empty graph. Source citations still need their own current proof.
    func confirmedSnapshot(observation: GraphOwnerObservation) async throws -> GraphOwnerSnapshot {
        let current = try session()
        guard observation.accountID == current.uid, observation.keyGeneration == current.generation,
              let epoch = observation.gate.currentEpoch() else { throw GraphOwnerRepositoryError.unavailable }
        let first = try await snapshotPass(session: current, observation: observation, epoch: epoch)
        let second = try await snapshotPass(session: current, observation: observation, epoch: epoch)
        try check(current)
        guard observation.gate.isCurrent(epoch) else { throw GraphOwnerRepositoryError.staleSnapshot }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let firstData = try encoder.encode(first)
        let secondData = try encoder.encode(second)
        guard firstData == secondData else { throw GraphOwnerRepositoryError.staleSnapshot }

        let filtered = GraphOwnerRelationshipFilter.filter(identities: second.identities, relationships: second.relationships)
        let revision = SHA256.hash(data: secondData).map { String(format: "%02x", $0) }.joined()
        return GraphOwnerSnapshot(accountID: current.uid, keyGeneration: current.generation, revision: revision,
            identities: second.identities, relationships: filtered.eligible, staleRelationshipIDs: filtered.stale, notes: second.notes,
            observationEpoch: epoch)
    }

    /// Publication is synchronous under the same gate listeners invalidate.
    /// This fences observed changes, not Firebase's private pre-listener window.
    func publish(_ snapshot: GraphOwnerSnapshot, observation: GraphOwnerObservation,
                 apply: (GraphOwnerSnapshot) throws -> Void) throws {
        let current = try session()
        guard snapshot.accountID == current.uid, snapshot.keyGeneration == current.generation,
              observation.accountID == current.uid, observation.keyGeneration == current.generation else {
            throw GraphOwnerRepositoryError.staleSession
        }
        try observation.gate.withCurrent(snapshot.observationEpoch) { try apply(snapshot) }
    }

    private func snapshotPass(session: Session, observation: GraphOwnerObservation,
                              epoch: UInt64) async throws -> SnapshotPass {
        var budget = GraphOwnerSnapshotBudget()
        let identityDocuments = try await snapshotDocuments(kind: "graphOwnerIdentities", session: session,
            observation: observation, epoch: epoch, budget: &budget)
        let relationshipDocuments = try await snapshotDocuments(kind: "graphOwnerRelationships", session: session,
            observation: observation, epoch: epoch, budget: &budget)

        let noteDocuments = try await snapshotDocuments(kind: "graphOwnerNotes", session: session,
            observation: observation, epoch: epoch, budget: &budget)

        var identities: [GraphOwnerEntry<GraphOwnerIdentity>] = []
        for document in identityDocuments {
            guard let id = UUID(uuidString: document.documentID), Self.id(id) == document.documentID else {
                throw GraphOwnerRepositoryError.invalidRecord
            }
            let record = try Self.decode(GraphOwnerIdentity.self, data: document.data(), cipher: session.cipher,
                                         context: Self.context(session.uid, "graphOwnerIdentities", id))
            if let identity = record.value {
                guard identity.id == id, Self.validIdentity(identity) else { throw GraphOwnerRepositoryError.invalidRecord }
            }
            identities.append(.init(id: id, revision: record.revision, etag: record.etag, value: record.value))
        }
        var relationships: [GraphOwnerEntry<GraphOwnerRelationship>] = []
        for document in relationshipDocuments {
            guard let id = UUID(uuidString: document.documentID), Self.id(id) == document.documentID else {
                throw GraphOwnerRepositoryError.invalidRecord
            }
            let record = try Self.decode(GraphOwnerRelationship.self, data: document.data(), cipher: session.cipher,
                                         context: Self.context(session.uid, "graphOwnerRelationships", id))
            if let relationship = record.value {
                guard relationship.id == id, Self.validRelationship(relationship) else { throw GraphOwnerRepositoryError.invalidRecord }
            }
            relationships.append(.init(id: id, revision: record.revision, etag: record.etag, value: record.value))
        }
        var notes: [GraphOwnerEntry<GraphOwnerNote>] = []
        for document in noteDocuments {
            guard let id = UUID(uuidString: document.documentID), Self.id(id) == document.documentID else {
                throw GraphOwnerRepositoryError.invalidRecord
            }
            let record = try Self.decode(GraphOwnerNote.self, data: document.data(), cipher: session.cipher,
                                         context: Self.context(session.uid, "graphOwnerNotes", id))
            if let note = record.value {
                guard note.pageID == id, note.markdown.utf8.count <= 64_000 else { throw GraphOwnerRepositoryError.invalidRecord }
            }
            notes.append(.init(id: id, revision: record.revision, etag: record.etag, value: record.value))
        }
        notes.sort { Self.id($0.id) < Self.id($1.id) }
        identities.sort { Self.id($0.id) < Self.id($1.id) }
        relationships.sort { Self.id($0.id) < Self.id($1.id) }
        return SnapshotPass(identities: identities, relationships: relationships, notes: notes)
    }

    /// Read bounded server pages. Exceeding a limit is an explicit error, not
    /// a silently truncated graph. The observer still needs physical-device
    /// performance verification and a scalable account-wide mutation marker.
    private func snapshotDocuments(kind: String, session: Session, observation: GraphOwnerObservation,
                                   epoch: UInt64, budget: inout GraphOwnerSnapshotBudget) async throws -> [QueryDocumentSnapshot] {
        var documents: [QueryDocumentSnapshot] = []
        var cursor: QueryDocumentSnapshot?
        while true {
            var query: Query = collection(kind, uid: session.uid).order(by: FieldPath.documentID()).limit(to: 64)
            if let cursor { query = query.start(afterDocument: cursor) }
            let page = try await query.getDocuments(source: .server)
            try check(session)
            guard !page.metadata.isFromCache, !page.metadata.hasPendingWrites,
                  page.documents.allSatisfy({ !$0.metadata.isFromCache && !$0.metadata.hasPendingWrites }) else {
                throw GraphOwnerRepositoryError.unavailable
            }
            guard observation.gate.isCurrent(epoch) else { throw GraphOwnerRepositoryError.staleSnapshot }
            for document in page.documents {
                guard let payload = document.data()["payload"] as? [String: Any],
                      let ciphertext = payload["ct"] as? String else { throw GraphOwnerRepositoryError.invalidRecord }
                try budget.accept(ciphertextBytes: ciphertext.utf8.count, collectionCount: documents.count + 1)
                documents.append(document)
            }
            guard page.documents.count == 64, let last = page.documents.last else { break }
            cursor = last
        }
        return documents
    }

    private static func validIdentity(_ identity: GraphOwnerIdentity) -> Bool {
        !identity.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && identity.name.utf8.count <= 512 && identity.aliases.count <= 40
            && identity.aliases.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 512 }
    }

    private static func validRelationship(_ relation: GraphOwnerRelationship) -> Bool {
        relation.subjectID != relation.objectID && relation.subjectRevision > 0 && relation.objectRevision > 0
            && !relation.predicate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && relation.predicate.utf8.count <= 512 && !relation.evidence.isEmpty && relation.evidence.count <= 24
            && relation.evidence.allSatisfy(validEvidence)
    }

    private static func validEvidence(_ evidence: GraphOwnerEvidence) -> Bool {
        guard (try? GraphEvidenceReference(evidence.sourceID)) != nil,
              evidence.sourceID.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              evidence.sourceDigest.utf8.count == 64,
              evidence.sourceDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let generation = evidence.sourceGeneration, generation > 0, generation <= 9_007_199_254_740_991,
              !evidence.assertionID.isEmpty, evidence.assertionID.utf8.count <= 200,
              !evidence.assertionID.contains("/"),
              evidence.assertionID.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              !evidence.excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              evidence.excerpt.count <= 500 else { return false }
        guard (evidence.recordedPassageID == nil) == (evidence.recordedPassageDigest == nil) else { return false }
        if let id = evidence.recordedPassageID, let digest = evidence.recordedPassageDigest {
            guard !id.isEmpty, id.utf8.count <= 512, !id.contains("/"),
                  digest.utf8.count == 64,
                  digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        }
        return true
    }
}
