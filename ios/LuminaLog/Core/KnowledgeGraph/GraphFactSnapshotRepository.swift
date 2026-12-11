import Foundation

/// Reads only the currently authorized fact snapshot. This is not an entity or
/// relationship repository: facts do not by themselves establish stable graph
/// identities. Consumers must clear applied data when the coordinator reports
/// a source change, lock or account transition.
@MainActor
final class GraphFactSnapshotRepository {
    private let store: GraphSnapshotStore
    private let ticket: GraphPublicationTicket

    init(store: GraphSnapshotStore, ticket: GraphPublicationTicket) {
        self.store = store
        self.ticket = ticket
    }

    @discardableResult
    func publishFacts(_ apply: ([UserFact]) -> Void) async throws -> Bool {
        var decodingError: Error?
        let published = try await store.publishRoot(for: ticket) { payload in
            do {
                apply(try GraphFactsSnapshotCodec.decode(payload))
            } catch {
                decodingError = error
            }
        }
        if let decodingError { throw decodingError }
        return published
    }
}
