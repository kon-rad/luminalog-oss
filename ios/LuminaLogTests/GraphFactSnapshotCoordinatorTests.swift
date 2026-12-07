import CryptoKit
import Foundation
import XCTest
@testable import LuminaLog

private final class GraphCoordinatorSecrets: SecretStore {
    private var storage: [String: Data] = [:]
    func data(for account: String) -> Data? { storage[account] }
    func set(_ data: Data, for account: String) { storage[account] = data }
    func remove(for account: String) { storage.removeValue(forKey: account) }
}

@MainActor
final class GraphFactSnapshotCoordinatorTests: XCTestCase {
    func testOnlyCompleteServerSnapshotMayReplaceFacts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphCoordinatorSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" }, directory: dir, protectedDataAvailable: { true })
        let authority = GraphPublicationAuthority(currentIdentity: { GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation) })
        let ticket = try authority.beginSession()
        let store = GraphSnapshotStore(database: database, authority: authority)
        var ready: XCTestExpectation?
        let coordinator = GraphFactSnapshotCoordinator(store: store, authority: authority, ticket: ticket) { status in
            if status == .ready { ready?.fulfill(); ready = nil }
        }
        let first = UserFactFixtures.fact("first", subject: "One")
        let second = UserFactFixtures.fact("second", subject: "Two")
        ready = expectation(description: "first snapshot")
        let e1 = try XCTUnwrap(ready)
        coordinator.receive(isFromCache: false, hasPendingWrites: false) { [first, second] }
        await fulfillment(of: [e1], timeout: 10)
        var ids: [String] = []
        let reader = GraphFactSnapshotRepository(store: store, ticket: ticket)
        _ = try await reader.publishFacts { ids = $0.map(\.id) }
        XCTAssertEqual(Set(ids), ["first", "second"])

        coordinator.receive(isFromCache: true, hasPendingWrites: true) {
            XCTFail("pending snapshots must not be decoded for publication")
            return []
        }
        do {
            _ = try await store.publishRoot(for: ticket) { _ in XCTFail("pending removal published stale root") }
            XCTFail("pending removal must invalidate the root")
        } catch { }

        ready = expectation(description: "metadata-only server acknowledgement")
        let e3 = try XCTUnwrap(ready)
        coordinator.receive(isFromCache: false, hasPendingWrites: false) { [first] }
        await fulfillment(of: [e3], timeout: 10)
        _ = try await store.publishRoot(for: ticket) { ids = (try? GraphFactsSnapshotCodec.decode($0).map(\.id)) ?? [] }
        XCTAssertEqual(ids, ["first"], "a fully decoded server acknowledgement removes the absent fact")
        coordinator.stop()
        database.close()
        _ = await database.waitUntilClosed()
    }

    func testCachedOrUndecodableEventsInvalidateWithoutPublishing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphCoordinatorSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" }, directory: dir, protectedDataAvailable: { true })
        let authority = GraphPublicationAuthority(currentIdentity: { GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation) })
        let ticket = try authority.beginSession()
        let store = GraphSnapshotStore(database: database, authority: authority)
        var ready: XCTestExpectation?
        let coordinator = GraphFactSnapshotCoordinator(store: store, authority: authority, ticket: ticket) { status in
            if status == .ready { ready?.fulfill(); ready = nil }
        }
        ready = expectation(description: "initial")
        let e1 = try XCTUnwrap(ready)
        let fact = UserFactFixtures.fact("one")
        coordinator.receive(isFromCache: false, hasPendingWrites: false) { [fact] }
        await fulfillment(of: [e1], timeout: 10)
        coordinator.receive(isFromCache: true, hasPendingWrites: false) { XCTFail("cache must not decode"); return [] }
        do { _ = try await store.publishRoot(for: ticket) { _ in XCTFail("stale root published") }; XCTFail("cache event must invalidate") } catch { }
        enum FixtureError: Error { case undecodable }
        coordinator.receive(isFromCache: false, hasPendingWrites: false) { throw FixtureError.undecodable }
        do { _ = try await store.publishRoot(for: ticket) { _ in XCTFail("invalid root published") }; XCTFail("decode error must stay dirty") } catch { }
        coordinator.stop()
        database.close()
        _ = await database.waitUntilClosed()
    }
}
