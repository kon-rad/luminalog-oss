import FirebaseFirestore
import Foundation

struct GraphOwnerEntry<Value: Codable & Sendable>: Codable, Sendable {
    let id: UUID
    let revision: Int64
    let etag: String
    /// Nil preserves an encrypted owner tombstone without making it an edge.
    let value: Value?
}

struct GraphOwnerSnapshot: Sendable {
    let accountID: String
    let keyGeneration: UUID
    let revision: String
    let identities: [GraphOwnerEntry<GraphOwnerIdentity>]
    /// Includes active, endpoint-current relationships and relationship tombstones.
    let relationships: [GraphOwnerEntry<GraphOwnerRelationship>]
    /// Explicit conflict metadata only; these IDs must never become graph edges.
    let staleRelationshipIDs: [UUID]
    /// Server-confirmed owner notes and encrypted deletion tombstones.
    let notes: [GraphOwnerEntry<GraphOwnerNote>]
    let observationEpoch: UInt64
}

struct GraphOwnerSnapshotBudget {
    private(set) var ciphertextBytes = 0

    mutating func accept(ciphertextBytes: Int, collectionCount: Int) throws {
        guard ciphertextBytes >= 0, ciphertextBytes <= 100_000,
              collectionCount <= 1_000,
              ciphertextBytes <= 8 * 1_024 * 1_024 - self.ciphertextBytes else {
            throw GraphOwnerRepositoryError.snapshotTooLarge
        }
        self.ciphertextBytes += ciphertextBytes
    }
}

enum GraphOwnerRelationshipFilter {
    static func filter(identities: [GraphOwnerEntry<GraphOwnerIdentity>],
                       relationships: [GraphOwnerEntry<GraphOwnerRelationship>])
        -> (eligible: [GraphOwnerEntry<GraphOwnerRelationship>], stale: [UUID]) {
        let identitiesByID = Dictionary(uniqueKeysWithValues: identities.map { ($0.id, $0) })
        var eligible: [GraphOwnerEntry<GraphOwnerRelationship>] = []
        var stale: [UUID] = []
        for record in relationships {
            guard let relation = record.value else { eligible.append(record); continue }
            guard let subject = identitiesByID[relation.subjectID], subject.value != nil,
                  subject.revision == relation.subjectRevision,
                  let object = identitiesByID[relation.objectID], object.value != nil,
                  object.revision == relation.objectRevision else {
                stale.append(record.id)
                continue
            }
            eligible.append(record)
        }
        return (eligible, stale)
    }
}

/// The SDK may deliver listeners on any configured queue. Invalidating this
/// lock-protected epoch happens synchronously on that queue before notifying
/// the caller, so publication cannot race an already-observed update.
final class GraphOwnerObservationGate: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let onInvalidated: @Sendable () -> Void
    private var epoch: UInt64 = 0
    private var ready = [false, false, false]
    private var closed = false
    private var publishing = false
    private var deferredInvalidation = false

    init(onInvalidated: @escaping @Sendable () -> Void = {}) {
        self.onInvalidated = onInvalidated
    }

    func observed(_ index: Int, serverConfirmed: Bool) {
        lock.lock()
        guard !closed, ready.indices.contains(index) else { lock.unlock(); return }
        epoch &+= 1
        ready[index] = serverConfirmed
        if publishing {
            // A same-thread callback can reenter an apply closure. Record it
            // now and clear UI before the outer publication call returns.
            deferredInvalidation = true
            lock.unlock()
            return
        }
        lock.unlock()
        onInvalidated()
    }

    func currentEpoch() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return !closed && ready.allSatisfy { $0 } ? epoch : nil
    }

    func isCurrent(_ expected: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed && ready.allSatisfy { $0 } && epoch == expected
    }

    func withCurrent<T>(_ expected: UInt64, apply: () throws -> T) throws -> T {
        lock.lock()
        guard !closed, !publishing, ready.allSatisfy({ $0 }), epoch == expected else {
            lock.unlock()
            throw GraphOwnerRepositoryError.staleSnapshot
        }
        publishing = true
        let outcome: Result<T, Error>
        do { outcome = .success(try apply()) } catch { outcome = .failure(error) }
        publishing = false
        let notify = deferredInvalidation
        deferredInvalidation = false
        let stillCurrent = !closed && ready.allSatisfy { $0 } && epoch == expected
        lock.unlock()
        if notify { onInvalidated() }
        guard stillCurrent else { throw GraphOwnerRepositoryError.staleSnapshot }
        return try outcome.get()
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        epoch &+= 1
        if publishing {
            deferredInvalidation = true
            lock.unlock()
            return
        }
        lock.unlock()
        onInvalidated()
    }
}

/// Register before reading. The invalidation callback may be called from the
/// Firestore callback queue and must be thread-safe; UI clearing must be sent
/// to the main actor. Listener errors and cache/pending snapshots fail closed.
@MainActor
final class GraphOwnerObservation {
    let accountID: String
    let keyGeneration: UUID
    let gate: GraphOwnerObservationGate
    private var listeners: [ListenerRegistration] = []

    init(accountID: String, keyGeneration: UUID, identities: Query, relationships: Query, notes: Query,
         onInvalidated: @escaping @Sendable () -> Void) {
        self.accountID = accountID
        self.keyGeneration = keyGeneration
        self.gate = GraphOwnerObservationGate(onInvalidated: onInvalidated)
        let gate = self.gate
        for (index, query) in [identities, relationships, notes].enumerated() {
            listeners.append(query.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
                let confirmed = error == nil && snapshot != nil
                    && snapshot?.metadata.isFromCache == false
                    && snapshot?.metadata.hasPendingWrites == false
                    && (snapshot?.documents.count ?? 1_001) <= 1_000
                    && snapshot?.documents.allSatisfy { !$0.metadata.isFromCache && !$0.metadata.hasPendingWrites } == true
                gate.observed(index, serverConfirmed: confirmed)
            })
        }
    }

    func close() {
        gate.close()
        listeners.forEach { $0.remove() }
        listeners.removeAll()
    }

    deinit {
        gate.close()
        listeners.forEach { $0.remove() }
    }
}
