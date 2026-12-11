import FirebaseFirestore
import Foundation

/// Thread-safe fence invalidated synchronously on the Firestore callback queue,
/// before a caller is notified to clear previously displayed private state.
final class GraphSourceObservationGate: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let onInvalidated: @Sendable () -> Void
    private var epoch: UInt64 = 0
    private var ready: [Bool]
    private var closed = false
    private var publishing = false
    private var deferredInvalidation = false

    init(count: Int, onInvalidated: @escaping @Sendable () -> Void = {}) {
        ready = Array(repeating: false, count: count)
        self.onInvalidated = onInvalidated
    }

    func observed(_ index: Int, serverConfirmed: Bool) {
        lock.lock()
        guard !closed, ready.indices.contains(index) else { lock.unlock(); return }
        epoch &+= 1
        ready[index] = serverConfirmed
        if publishing {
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
        let outcome: Result<T, Swift.Error>
        do { outcome = .success(try apply()) } catch { outcome = .failure(error) }
        publishing = false
        let notify = deferredInvalidation
        deferredInvalidation = false
        let valid = !closed && ready.allSatisfy { $0 } && epoch == expected
        lock.unlock()
        if notify { onInvalidated() }
        guard valid else { throw GraphOwnerRepositoryError.staleSnapshot }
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

/// Listens to every cited assertion, source document, and conversation message
/// collection before graph reads are allowed. Empty/missing documents still
/// require an authoritative callback; the resolver decides whether to exclude
/// the corresponding citation. Listener errors, cache and pending writes keep
/// the gate unavailable rather than turning unknown records into deletions.
@MainActor
final class GraphSourceObservation {
    enum Error: Swift.Error { case tooManySources, invalidAssertion }
    let gate: GraphSourceObservationGate
    let id = UUID()
    private var listeners: [ListenerRegistration] = []

    private enum Target {
        case document(DocumentReference)
        case messages(Query)
    }

    init(firestore: Firestore, accountID: String, evidence: [GraphOwnerEvidence],
         onInvalidated: @escaping @Sendable () -> Void) throws {
        var targets: [String: Target] = [:]
        for item in evidence {
            guard !item.assertionID.isEmpty, !item.assertionID.contains("/"), item.assertionID.utf8.count <= 512 else {
                throw Error.invalidAssertion
            }
            let factKey = "fact|" + item.assertionID
            targets[factKey] = .document(firestore.collection("userFacts").document(accountID).collection("facts").document(item.assertionID))
            let reference = try GraphEvidenceReference(item.sourceID)
            switch reference.kind {
            case .journal:
                targets["journal|" + reference.documentID] = .document(firestore.collection("journals").document(reference.documentID))
            case .chat, .call, .lifeStory:
                let parent = firestore.collection("chats").document(reference.documentID)
                targets["chat|" + reference.documentID] = .document(parent)
                targets["messages|" + reference.documentID] = .messages(parent.collection("messages").limit(to: 4_097))
            }
        }
        guard targets.count <= 4_096 else { throw Error.tooManySources }
        let sorted = targets.keys.sorted()
        let gate = GraphSourceObservationGate(count: sorted.count, onInvalidated: onInvalidated)
        self.gate = gate
        for (index, key) in sorted.enumerated() {
            guard let target = targets[key] else { continue }
            switch target {
            case .document(let document):
                listeners.append(document.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
                    let confirmed = error == nil && snapshot != nil && snapshot?.metadata.isFromCache == false
                        && snapshot?.metadata.hasPendingWrites == false
                    gate.observed(index, serverConfirmed: confirmed)
                })
            case .messages(let query):
                listeners.append(query.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
                    let confirmed = error == nil && snapshot != nil && snapshot?.metadata.isFromCache == false
                        && snapshot?.metadata.hasPendingWrites == false && (snapshot?.documents.count ?? 4_097) <= 4_096
                        && snapshot?.documents.allSatisfy { !$0.metadata.isFromCache && !$0.metadata.hasPendingWrites } == true
                    gate.observed(index, serverConfirmed: confirmed)
                })
            }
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
