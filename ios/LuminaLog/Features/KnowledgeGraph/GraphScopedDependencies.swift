import FirebaseFirestore
import Foundation

/// Narrow dependencies keep the repository testable without a live account;
/// production uses the owner and source observation implementations below.
@MainActor
protocol GraphScopedOwnerAccess: AnyObject {
    func startObserving(_ onInvalidated: @escaping @Sendable () -> Void) throws
    func confirmedSnapshot() async throws -> GraphOwnerSnapshot
    func publish(_ snapshot: GraphOwnerSnapshot, apply: (GraphOwnerSnapshot) throws -> Void) throws
    func close()
}

@MainActor
final class LiveGraphScopedOwnerAccess: GraphScopedOwnerAccess {
    private let repository: GraphOwnerRepository
    private var observation: GraphOwnerObservation?
    private var invalidationHandler: (@Sendable () -> Void)?

    init(repository: GraphOwnerRepository) { self.repository = repository }
    func startObserving(_ onInvalidated: @escaping @Sendable () -> Void) throws {
        guard repository.callbacksOnMainQueue, observation == nil else { throw KnowledgeGraphAvailabilityError.indexing }
        invalidationHandler = onInvalidated
        observation = try repository.observe(onInvalidated: onInvalidated)
    }
    func confirmedSnapshot() async throws -> GraphOwnerSnapshot {
        guard let current = observation else { throw KnowledgeGraphAvailabilityError.indexing }
        if current.gate.currentEpoch() == nil {
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if current.gate.currentEpoch() != nil { break }
            }
        }
        return try await repository.confirmedSnapshot(observation: current)
    }
    func publish(_ snapshot: GraphOwnerSnapshot, apply: (GraphOwnerSnapshot) throws -> Void) throws {
        guard let observation else { throw KnowledgeGraphAvailabilityError.indexing }
        try repository.publish(snapshot, observation: observation, apply: apply)
    }
    func close() {
        observation?.close()
        observation = nil
    }
}

@MainActor
protocol GraphScopedSourceObserving: AnyObject {
    var id: UUID { get }
    func currentEpoch() -> UInt64?
    func isCurrent(_ epoch: UInt64) -> Bool
    func withCurrent(_ epoch: UInt64, apply: () throws -> Void) throws
    func close()
}

extension GraphSourceObservation: GraphScopedSourceObserving {
    func currentEpoch() -> UInt64? { gate.currentEpoch() }
    func isCurrent(_ epoch: UInt64) -> Bool { gate.isCurrent(epoch) }
    func withCurrent(_ epoch: UInt64, apply: () throws -> Void) throws {
        try gate.withCurrent(epoch, apply: apply)
    }
}

@MainActor
protocol GraphScopedEvidenceResolving: AnyObject {
    var accountID: String { get }
    var keyGeneration: UUID { get }
    func resolve(_ evidence: GraphOwnerEvidence) async throws -> GraphVerifiedAssertionEvidence
}

extension GraphAssertionEvidenceResolver: GraphScopedEvidenceResolving {}

typealias GraphScopedSourceFactory = @MainActor (_ accountID: String, _ evidence: [GraphOwnerEvidence],
                                                 _ onInvalidated: @escaping @Sendable () -> Void) throws -> any GraphScopedSourceObserving
