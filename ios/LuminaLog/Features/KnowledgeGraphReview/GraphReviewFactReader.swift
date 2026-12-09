import FirebaseFirestore
import Foundation

/// Server-confirmed, bounded facts for an owner-selected citation. The owner
/// decides whether a citing fact actually supports the suggested relationship.
@MainActor
final class GraphReviewFactReader {
    private let auth: AuthService
    private let keys: UserKeyStore
    private let accountID: String
    private let generation: UUID
    private let query: Query
    private let gate: GraphSourceObservationGate
    private var listener: ListenerRegistration?

    init(auth: AuthService, keys: UserKeyStore, accountID: String, firestore: Firestore = .firestore(),
         onInvalidated: @escaping @Sendable () -> Void) throws {
        guard firestore.settings.dispatchQueue === DispatchQueue.main,
              auth.currentUserId == accountID, keys.ownerID == accountID, keys.currentCipher != nil else {
            throw GraphEvidenceError.unavailable
        }
        self.auth = auth
        self.keys = keys
        self.accountID = accountID
        self.generation = keys.generation
        self.query = firestore.collection("userFacts").document(accountID).collection("facts").limit(to: 1_001)
        let gate = GraphSourceObservationGate(count: 1, onInvalidated: onInvalidated)
        self.gate = gate
        self.listener = query.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
            let confirmed = error == nil && snapshot != nil && snapshot?.metadata.isFromCache == false
                && snapshot?.metadata.hasPendingWrites == false && (snapshot?.documents.count ?? 1_001) <= 1_000
                && snapshot?.documents.allSatisfy { !$0.metadata.isFromCache && !$0.metadata.hasPendingWrites } == true
            gate.observed(0, serverConfirmed: confirmed)
        }
    }

    func capture(sourceID: String) async throws -> (facts: [GraphReviewCitingFact], epoch: UInt64) {
        _ = try GraphEvidenceReference(sourceID)
        try checkSession()
        guard let epoch = gate.currentEpoch() else { throw GraphEvidenceError.unavailable }
        let first = try await read(sourceID: sourceID, epoch: epoch)
        let second = try await read(sourceID: sourceID, epoch: epoch)
        guard first == second else { throw GraphEvidenceError.sourceChanged }
        try checkSession()
        guard gate.isCurrent(epoch) else { throw GraphEvidenceError.sourceChanged }
        return (second, epoch)
    }

    func withCurrent(_ epoch: UInt64, apply: () throws -> Void) throws {
        try checkSession()
        try gate.withCurrent(epoch, apply: apply)
    }

    func close() { gate.close(); listener?.remove(); listener = nil }
    deinit { gate.close(); listener?.remove() }

    private func checkSession() throws {
        guard auth.currentUserId == accountID, keys.ownerID == accountID,
              keys.generation == generation, keys.currentCipher != nil else { throw GraphEvidenceError.accountChanged }
    }

    private func read(sourceID: String, epoch: UInt64) async throws -> [GraphReviewCitingFact] {
        let snapshot = try await query.getDocuments(source: .server)
        try checkSession()
        guard gate.isCurrent(epoch), !snapshot.metadata.isFromCache, !snapshot.metadata.hasPendingWrites,
              snapshot.documents.count <= 1_000,
              snapshot.documents.allSatisfy({ !$0.metadata.isFromCache && !$0.metadata.hasPendingWrites }),
              let cipher = keys.currentCipher else { throw GraphEvidenceError.unavailable }
        var results: [GraphReviewCitingFact] = []
        for document in snapshot.documents {
            let fact = try UserFactGraphDecoding.decode(document.data(), id: document.documentID, cipher: cipher)
            if fact.status != .rejected && fact.evidenceRefs.contains(where: { $0.encoded == sourceID }) {
                guard !fact.statement.isEmpty, fact.statement.utf8.count <= 4_000 else { throw GraphEvidenceError.invalidEvidence }
                results.append(.init(id: fact.id, statement: fact.statement))
            }
        }
        return results.sorted { $0.id < $1.id }
    }
}
