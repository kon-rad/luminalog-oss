import FirebaseFirestore
import Foundation

/// Locators are indexing metadata only. They are not permission to display a
/// candidate: resolve the current source and use the transactional load API.
struct GraphCandidateLocator: Equatable, Sendable {
    let sourceID: String
    let sourceDigest: String
    let revision: Int64
    let sourceGeneration: Int64
}

struct GraphCandidateListing: Sendable {
    let accountID: String
    let keyGeneration: UUID
    let epoch: UInt64
    let locators: [GraphCandidateLocator]
}

@MainActor
final class GraphCandidateObservation {
    let accountID: String
    let keyGeneration: UUID
    let gate: GraphSourceObservationGate
    private var listeners: [ListenerRegistration] = []

    init(accountID: String, keyGeneration: UUID, candidates: Query, tombstones: Query,
         onInvalidated: @escaping @Sendable () -> Void) {
        self.accountID = accountID; self.keyGeneration = keyGeneration
        let gate = GraphSourceObservationGate(count: 2, onInvalidated: onInvalidated)
        self.gate = gate
        for (index, query) in [candidates, tombstones].enumerated() {
            listeners.append(query.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
                let valid = error == nil && snapshot != nil && snapshot?.metadata.isFromCache == false
                    && snapshot?.metadata.hasPendingWrites == false && (snapshot?.documents.count ?? 1001) <= 1000
                    && snapshot?.documents.allSatisfy { !$0.metadata.isFromCache && !$0.metadata.hasPendingWrites } == true
                gate.observed(index, serverConfirmed: valid)
            })
        }
    }

    func withCurrent(_ epoch: UInt64, apply: () throws -> Void) throws { try gate.withCurrent(epoch, apply: apply) }
    func close() { gate.close(); listeners.forEach { $0.remove() }; listeners.removeAll() }
    deinit { gate.close(); listeners.forEach { $0.remove() } }
}
