import FirebaseFirestore
import Foundation
import UIKit

@MainActor
private final class JournalReviewObservation: GraphReviewObservation {
    private var cancelAction: (() -> Void)?
    init(_ cancel: @escaping () -> Void) { cancelAction = cancel }
    func cancel() { cancelAction?(); cancelAction = nil }
}

/// A single selected journal candidate. This adapter remains behind the graph
/// release gate: Firestore commits do not yet fence auth/consent revocation.
@MainActor
final class JournalGraphReviewProvider: GraphSuggestionReviewProvider {
    private let locator: GraphCandidateLocator
    private let auth: AuthService
    private let keys: UserKeyStore
    private let scope: KnowledgeGraphScope
    private let candidates: GraphCandidateRepository
    private let owners: GraphOwnerRepository
    private let evidence: GraphEvidenceReader
    private let resolver: GraphAssertionEvidenceResolver
    private var candidateObservation: GraphCandidateObservation?
    private var ownerObservation: GraphOwnerObservation?
    private var facts: GraphReviewFactReader?
    private var journalListener: ListenerRegistration?
    private var journalGate: GraphSourceObservationGate?
    private var keyObservation: UUID?
    private var authTask: Task<Void, Never>?
    private var handlers: [UUID: @MainActor () -> Void] = [:]
    private var current: (GraphReviewSnapshot, GraphCandidateListing, GraphOwnerSnapshot, UInt64, UInt64)?

    init(locator: GraphCandidateLocator, auth: AuthService, keys: UserKeyStore, accountID: String,
         firestore: Firestore = .firestore()) throws {
        let reference = try GraphEvidenceReference(locator.sourceID)
        guard reference.kind == .journal, firestore.settings.dispatchQueue === DispatchQueue.main,
              auth.currentUserId == accountID, keys.ownerID == accountID, keys.currentCipher != nil else {
            throw GraphEvidenceError.unavailable
        }
        self.locator = locator; self.auth = auth; self.keys = keys
        self.scope = .init(accountID: accountID, keyGeneration: keys.generation)
        self.candidates = GraphCandidateRepository(auth: auth, keys: keys, db: firestore)
        self.owners = GraphOwnerRepository(auth: auth, keys: keys, db: firestore)
        self.evidence = try GraphEvidenceReader(auth: auth, keys: keys, accountID: accountID, firestore: firestore)
        self.resolver = try GraphAssertionEvidenceResolver(auth: auth, keys: keys, accountID: accountID, firestore: firestore)
        let changed: @Sendable () -> Void = { [weak self] in MainActor.assumeIsolated { self?.invalidate() } }
        self.candidateObservation = try candidates.observe(onInvalidated: changed)
        self.ownerObservation = try owners.observe(onInvalidated: changed)
        self.facts = try GraphReviewFactReader(auth: auth, keys: keys, accountID: accountID, firestore: firestore, onInvalidated: changed)
        let gate = GraphSourceObservationGate(count: 1, onInvalidated: changed)
        self.journalGate = gate
        self.journalListener = firestore.collection("journals").document(reference.documentID)
            .addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
                gate.observed(0, serverConfirmed: error == nil && snapshot != nil && snapshot?.metadata.isFromCache == false
                    && snapshot?.metadata.hasPendingWrites == false)
            }
        self.keyObservation = keys.observeGeneration { [weak self] in self?.invalidate() }
        let changes = auth.authStateStream()
        self.authTask = Task { [weak self] in
            for await account in changes {
                guard !Task.isCancelled, let self else { return }
                if account != self.scope.accountID { self.invalidate() }
            }
        }
    }

    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any GraphReviewObservation {
        let id = UUID(); handlers[id] = handler
        return JournalReviewObservation { [weak self] in self?.handlers.removeValue(forKey: id) }
    }

    private func invalidate() { current = nil; for handler in Array(handlers.values) { handler() } }

    private func checkScope() throws {
        guard UIApplication.shared.isProtectedDataAvailable, auth.currentUserId == scope.accountID, keys.ownerID == scope.accountID,
              keys.generation == scope.keyGeneration, keys.currentCipher != nil else { throw GraphEvidenceError.accountChanged }
    }

    func publishCapture(apply: @MainActor (GraphReviewSnapshot) throws -> Void) async throws {
        try checkScope()
        guard let candidateObservation, let ownerObservation, let facts, let journalGate,
              let journalEpoch = journalGate.currentEpoch() else { throw GraphEvidenceError.unavailable }
        let listing = try await candidates.confirmedListing(observation: candidateObservation)
        guard listing.locators.contains(locator) else { throw GraphCandidateError.unavailable }
        let source = try await evidence.readCurrent(sourceID: locator.sourceID)
        guard source.digest == locator.sourceDigest, source.generation == locator.sourceGeneration else { throw GraphEvidenceError.sourceChanged }
        let candidateSource = GraphCandidateSource(sourceID: source.sourceID, revision: locator.revision,
            sourceDigest: source.digest, userPassages: source.passages.map(\.text), sourceGeneration: locator.sourceGeneration)
        let record = try await candidates.load(source: candidateSource) { try self.checkScope() }
        guard let record else { throw GraphCandidateError.unavailable }
        let owner = try await owners.confirmedSnapshot(observation: ownerObservation)
        let citing = try await facts.capture(sourceID: source.sourceID)
        let identity = GraphReviewIdentity(scope: scope, sourceID: source.sourceID, sourceRevision: locator.revision,
            sourceDigest: source.digest, candidateRevision: String(listing.epoch), permissionRevision: UUID().uuidString,
            sourceGeneration: locator.sourceGeneration)
        let entities = owner.identities.compactMap { entry -> GraphReviewAcceptedEntity? in
            guard let value = entry.value else { return nil }
            return .init(id: value.id, name: value.name, kind: value.kind.rawValue, context: nil)
        }
        let snapshot = GraphReviewSnapshot(identity: identity, sourceTitle: "Journal", source: candidateSource,
            record: record, acceptedEntities: entities, datedSource: source, citingFacts: citing.facts)
        try candidates.publish(listing, observation: candidateObservation) { _ in
            try owners.publish(owner, observation: ownerObservation) { _ in
                try journalGate.withCurrent(journalEpoch) {
                    try facts.withCurrent(citing.epoch) {
                        try self.checkScope(); try apply(snapshot)
                        self.current = (snapshot, listing, owner, journalEpoch, citing.epoch)
                    }
                }
            }
        }
    }

    func validate(_ identity: GraphReviewIdentity) throws {
        guard let (snapshot, listing, owner, journalEpoch, factEpoch) = current, snapshot.identity == identity,
              let candidateObservation, let ownerObservation, let facts, let journalGate else { throw GraphReviewError.staleSelection }
        try candidates.publish(listing, observation: candidateObservation) { _ in
            try owners.publish(owner, observation: ownerObservation) { _ in
                try journalGate.withCurrent(journalEpoch) { try facts.withCurrent(factEpoch) { try self.checkScope() } }
            }
        }
    }

    func acceptMention(expected: GraphReviewIdentity, mentionID: String, choice: GraphReviewEntityChoice) async throws {
        try validate(expected)
        guard let (snapshot, _, owner, _, _) = current,
              let mention = snapshot.record.mentions.first(where: { $0.id == mentionID }) else { throw GraphReviewError.staleSelection }
        let id: UUID, revision: Int64
        switch choice {
        case .createNew: id = UUID(); revision = 1
        case .existing(let selected):
            guard let entry = owner.identities.first(where: { $0.id == selected }), let value = entry.value,
                  value.kind.rawValue == mention.kind.rawValue else { throw GraphReviewError.staleSelection }
            id = selected; revision = entry.revision
        }
        let selection = GraphJournalMentionSelection(sourceID: locator.sourceID, sourceDigest: locator.sourceDigest, sourceGeneration: locator.sourceGeneration,
            candidateRevision: locator.revision, mentionID: mentionID, ownerIdentityID: id, ownerIdentityRevision: revision)
        switch choice {
        case .createNew:
            guard let kind = GraphOwnerIdentity.Kind(rawValue: mention.kind.rawValue) else { throw GraphReviewError.staleSelection }
            try await owners.createIdentityAndAcceptJournalMention(.init(id: id, kind: kind, name: mention.surface, aliases: []), selection: selection)
        case .existing: try await owners.acceptJournalMention(selection)
        }
        try checkScope()
    }

    func acceptRelationship(expected: GraphReviewIdentity, relationshipIndex: Int, subjectID: UUID, objectID: UUID,
                            assertionID: String, recordedPassage: GraphReviewRecordedPassage?) async throws {
        try validate(expected)
        guard let (snapshot, _, owner, _, _) = current, snapshot.record.relationships.indices.contains(relationshipIndex),
              snapshot.citingFacts.contains(where: { $0.id == assertionID }),
              let subject = owner.identities.first(where: { $0.id == subjectID && $0.value != nil }),
              let object = owner.identities.first(where: { $0.id == objectID && $0.value != nil }) else { throw GraphReviewError.staleSelection }
        let candidate = snapshot.record.relationships[relationshipIndex]
        if let recordedPassage, recordedPassage != GraphReviewRecordedPassage.unique(in: snapshot.datedSource, excerpt: candidate.excerpt) {
            throw GraphReviewError.staleSelection
        }
        let citation = GraphOwnerEvidence(sourceID: locator.sourceID, sourceDigest: locator.sourceDigest,
            assertionID: assertionID, excerpt: candidate.excerpt, sourceGeneration: locator.sourceGeneration, recordedPassageID: recordedPassage?.id,
            recordedPassageDigest: recordedPassage?.digest)
        let relation = GraphOwnerRelationship(id: UUID(), subjectID: subjectID, subjectRevision: subject.revision,
            predicate: candidate.predicate, objectID: objectID, objectRevision: object.revision, evidence: [citation])
        let selection = GraphJournalRelationshipSelection(sourceID: locator.sourceID, sourceGeneration: locator.sourceGeneration, candidateRevision: locator.revision,
            subjectID: candidate.subjectID, objectID: candidate.objectID, predicate: candidate.predicate, excerpt: candidate.excerpt)
        _ = try await owners.saveRelationship(relation, expectedRevision: nil, journalSelection: selection) { _ in
            _ = try await self.resolver.resolve(citation)
        }
        try checkScope()
    }

    deinit {
        journalGate?.close(); journalListener?.remove()
        authTask?.cancel()
        if let keyObservation {
            let store = keys
            Task { @MainActor in store.removeGenerationObserver(keyObservation) }
        }
    }
}
