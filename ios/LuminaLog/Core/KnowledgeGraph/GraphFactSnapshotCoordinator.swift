import Foundation
import UIKit

/// Status intentionally contains no journal content.
enum GraphFactSyncStatus: Equatable {
    case waitingForServer
    case syncing
    case ready
    case unavailable
}

/// Serializes complete, strictly decoded listener snapshots into the account's
/// encrypted snapshot store. An event must invalidate synchronously before
/// any decoding or asynchronous work starts.
@MainActor
final class GraphFactSnapshotCoordinator {
    private let store: GraphSnapshotStore
    private let authority: GraphPublicationAuthority
    private let ticket: GraphPublicationTicket
    private let onStatus: @MainActor (GraphFactSyncStatus) -> Void
    private var eventID = UUID()
    private var work: Task<Void, Never>?
    private var lockObserver: NSObjectProtocol?
    private var stopped = false

    init(store: GraphSnapshotStore, authority: GraphPublicationAuthority,
         ticket: GraphPublicationTicket, onStatus: @escaping @MainActor (GraphFactSyncStatus) -> Void) {
        self.store = store
        self.authority = authority
        self.ticket = ticket
        self.onStatus = onStatus
        lockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    deinit {
        work?.cancel()
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
    }

    /// Call only from the serial source callback. `decode` must decode every
    /// document or throw. Only a complete server snapshot with no pending
    /// local writes may replace the visible facts.
    func receive(isFromCache: Bool, hasPendingWrites: Bool,
                 decode: () throws -> [UserFact]) {
        guard !stopped else { return }
        eventID = UUID()
        let currentEvent = eventID
        work?.cancel()
        let invalidation: GraphSourceInvalidation
        do {
            invalidation = try store.sourceDidChange(for: ticket)
        } catch {
            stop()
            return
        }
        // Consumers clear visible fact-derived content synchronously for every
        // non-ready status. This callback precedes decoding and all awaits.
        onStatus(.syncing)
        guard !stopped else { return }
        guard !isFromCache, !hasPendingWrites else {
            onStatus(.waitingForServer)
            return
        }
        do {
            let facts = try decode()
            guard facts.allSatisfy({ !$0.id.isEmpty }), Set(facts.map(\.id)).count == facts.count else {
                throw GraphMaterializerError.invalidPage
            }
            let payload = try GraphFactsSnapshotCodec.encode(facts)
            work = Task { [weak self] in
                guard let self else { return }
                do {
                    let generation = try await store.advanceSourceGeneration(for: invalidation)
                    try Task.checkCancellation()
                    let staged = try await store.stage(payload, for: generation)
                    try Task.checkCancellation()
                    try await store.promote(staged)
                    try Task.checkCancellation()
                    guard !stopped, eventID == currentEvent else { return }
                    onStatus(.ready)
                } catch {
                    guard !stopped, eventID == currentEvent else { return }
                    onStatus(.unavailable)
                }
            }
        } catch {
            // The root remains dirty. Do not serve an incomplete decoded snapshot.
            onStatus(.unavailable)
        }
    }

    /// Called by the account owner when authentication changes or the view is
    /// torn down. Data held for reconciliation is not retained across sessions.
    func stop() {
        guard !stopped else { return }
        stopped = true
        eventID = UUID()
        work?.cancel()
        work = nil
        authority.invalidate()
        onStatus(.unavailable)
    }
}
