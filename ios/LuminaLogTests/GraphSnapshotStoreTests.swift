import CryptoKit
import Foundation
import XCTest
@testable import LuminaLog

private final class SnapshotTestSecrets: SecretStore {
    private var items: [String: Data] = [:]
    func data(for account: String) -> Data? { items[account] }
    func set(_ data: Data, for account: String) { items[account] = data }
    func remove(for account: String) { items.removeValue(forKey: account) }
}

@MainActor
final class GraphSnapshotStoreTests: XCTestCase {
    private func read(_ store: GraphSnapshotStore, ticket: GraphPublicationTicket) async throws -> Data? {
        var result: Data?
        _ = try await store.publishRoot(for: ticket) { result = $0 }
        return result
    }
    private func advance(_ store: GraphSnapshotStore, ticket: GraphPublicationTicket) async throws -> GraphSnapshotGeneration {
        let invalidation = try store.sourceDidChange(for: ticket)
        return try await store.advanceSourceGeneration(for: invalidation)
    }

    func testStagedRevisionIsInvisibleUntilAtomicPromotion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: SnapshotTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation)
        let authority = GraphPublicationAuthority { identity }
        let ticket = try authority.beginSession()
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        let store = GraphSnapshotStore(database: database, authority: authority)
        let generation = try await advance(store, ticket: ticket)
        let first = try await store.stage(Data("first synthetic".utf8), for: generation)
        do { _ = try await read(store, ticket: ticket); XCTFail("Unrefreshed generation was readable") } catch { }
        try await store.promote(first)
        let second = try await store.stage(Data("second synthetic".utf8), for: generation)
        let beforeSecondPromotion = try await read(store, ticket: ticket)
        XCTAssertEqual(beforeSecondPromotion, Data("first synthetic".utf8))
        try await store.promote(second)
        var published: Data?
        let didPublish = try await store.publishRoot(for: ticket) { published = $0 }
        XCTAssertTrue(didPublish)
        XCTAssertEqual(published, Data("second synthetic".utf8))
        database.close()
        _ = await database.waitUntilClosed()
    }

    func testObservedAccountRoundTripCannotReadOldRoot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: SnapshotTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let alice = GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation)
        var identity: GraphPublicationIdentity? = alice
        var account: String? = "alice"
        let authority = GraphPublicationAuthority { identity }
        let oldTicket = try authority.beginSession()
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { account },
                                         directory: directory, protectedDataAvailable: { true })
        let store = GraphSnapshotStore(database: database, authority: authority)
        let generation = try await advance(store, ticket: oldTicket)
        let staged = try await store.stage(Data("old synthetic".utf8), for: generation)
        try await store.promote(staged)
        account = "bob"
        identity = .init(accountID: "bob", keyGeneration: UUID())
        authority.accountChanged("bob")
        let bobTicket = try authority.beginSession()
        do { _ = try await read(store, ticket: bobTicket); XCTFail("Bob ticket used Alice database") } catch { }
        account = "alice"
        identity = alice
        authority.accountChanged("alice")
        let newTicket = try authority.beginSession()
        do { _ = try await read(store, ticket: oldTicket); XCTFail("Old epoch became readable") } catch { }
        let newRoot = try await read(store, ticket: newTicket)
        XCTAssertNil(newRoot)
        var published = false
        do { _ = try await store.publishRoot(for: oldTicket) { _ in published = true }; XCTFail("Old epoch published") } catch { }
        XCTAssertFalse(published)
        database.close()
        _ = await database.waitUntilClosed()
    }

    func testLateStagingCannotPublishAfterObservedRoundTrip() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: SnapshotTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let alice = GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation)
        var identity: GraphPublicationIdentity? = alice
        let authority = GraphPublicationAuthority { identity }
        let oldTicket = try authority.beginSession()
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        let store = GraphSnapshotStore(database: database, authority: authority)
        let generation = try await advance(store, ticket: oldTicket)
        let reached = expectation(description: "staging transaction reached commit")
        let proceed = DispatchSemaphore(value: 0)
        database.setTestHook(.beforeCommit) { reached.fulfill(); proceed.wait() }
        let task = Task { try await store.stage(Data("late synthetic".utf8), for: generation) }
        await fulfillment(of: [reached], timeout: 5)
        identity = .init(accountID: "bob", keyGeneration: UUID())
        authority.accountChanged("bob")
        _ = try authority.beginSession()
        identity = alice
        authority.accountChanged("alice")
        let newTicket = try authority.beginSession()
        proceed.signal()
        do { _ = try await task.value; XCTFail("Stale stage was returned") } catch { }
        let root = try await read(store, ticket: newTicket)
        XCTAssertNil(root)
        var published = false
        do { _ = try await store.publishRoot(for: oldTicket) { _ in published = true }; XCTFail("Stale stage published") } catch { }
        XCTAssertFalse(published)
        database.close()
        _ = await database.waitUntilClosed()
    }

    func testReopenDoesNotAdoptPreviousEpochRoot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: SnapshotTestSecrets())
        let key = SymmetricKey(size: .bits256)
        keys.install(dek: key, userId: "alice")
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation)
        let oldAuthority = GraphPublicationAuthority { identity }
        let oldTicket = try oldAuthority.beginSession()
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        let oldStore = GraphSnapshotStore(database: database, authority: oldAuthority)
        let generation = try await advance(oldStore, ticket: oldTicket)
        let staged = try await oldStore.stage(Data("previous synthetic".utf8), for: generation)
        try await oldStore.promote(staged)
        database.close()
        let didClose = await database.waitUntilClosed()
        XCTAssertTrue(didClose)

        // A new authority models a new process. It does not inherit the prior
        // in-memory epoch or authorize automatic adoption of the old root.
        let newAuthority = GraphPublicationAuthority { identity }
        let newTicket = try newAuthority.beginSession()
        let reopened = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        let newStore = GraphSnapshotStore(database: reopened, authority: newAuthority)
        let root = try await read(newStore, ticket: newTicket)
        XCTAssertNil(root)
        do { _ = try await read(newStore, ticket: oldTicket); XCTFail("Old process epoch became readable") } catch { }
        reopened.close()
        _ = await reopened.waitUntilClosed()
    }

    func testReorderedPromotionAndSourceDeletionCannotRestoreOldRoot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: SnapshotTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation)
        let authority = GraphPublicationAuthority { identity }
        let ticket = try authority.beginSession()
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        let store = GraphSnapshotStore(database: database, authority: authority)
        let generation = try await advance(store, ticket: ticket)
        let r1 = try await store.stage(Data("old synthetic".utf8), for: generation)
        let r2 = try await store.stage(Data("new synthetic".utf8), for: generation)
        try await store.promote(r2)
        do { try await store.promote(r1); XCTFail("Late R1 replaced R2") } catch { }
        let latest = try await read(store, ticket: ticket)
        XCTAssertEqual(latest, Data("new synthetic".utf8))

        let afterDeletion = try await advance(store, ticket: ticket)
        do { _ = try await read(store, ticket: ticket); XCTFail("Source change left the old root readable") } catch { }
        do { try await store.promote(r2); XCTFail("Deleted source was resurrected") } catch { }
        do { _ = try await store.stage(Data("stale".utf8), for: generation); XCTFail("Old generation staged") } catch { }
        let refreshed = try await store.stage(Data("after deletion".utf8), for: afterDeletion)
        try await store.promote(refreshed)
        let current = try await read(store, ticket: ticket)
        XCTAssertEqual(current, Data("after deletion".utf8))
        database.close()
        _ = await database.waitUntilClosed()
    }

    func testRootReadCannotPublishAfterNewPromotionStarts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: SnapshotTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation)
        let authority = GraphPublicationAuthority { identity }
        let ticket = try authority.beginSession()
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        let store = GraphSnapshotStore(database: database, authority: authority)
        let generation = try await advance(store, ticket: ticket)
        let r1 = try await store.stage(Data("first synthetic".utf8), for: generation)
        try await store.promote(r1)
        let r2 = try await store.stage(Data("second synthetic".utf8), for: generation)
        let reached = expectation(description: "first root read before publication")
        var release: AsyncStream<Void>.Continuation!
        let signal = AsyncStream<Void> { release = $0 }
        store.onNextRootRead {
            reached.fulfill()
            for await _ in signal { break }
        }
        var published: Data?
        let pending = Task { try await store.publishRoot(for: ticket) { published = $0 } }
        await fulfillment(of: [reached], timeout: 5)
        try await store.promote(r2)
        release.yield(())
        release.finish()
        do { _ = try await pending.value; XCTFail("Stale root was published") } catch { }
        XCTAssertNil(published)
        let current = try await read(store, ticket: ticket)
        XCTAssertEqual(current, Data("second synthetic".utf8))
        database.close()
        _ = await database.waitUntilClosed()
    }

    func testPublicationCannotStartDuringPendingRootMutation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: SnapshotTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation)
        let authority = GraphPublicationAuthority { identity }
        let ticket = try authority.beginSession()
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        let store = GraphSnapshotStore(database: database, authority: authority)
        let generation = try await advance(store, ticket: ticket)
        let old = try await store.stage(Data("old root".utf8), for: generation)
        try await store.promote(old)
        let new = try await store.stage(Data("new root".utf8), for: generation)
        let reached = expectation(description: "promotion is pending before commit")
        let proceed = DispatchSemaphore(value: 0)
        database.setTestHook(.beforeCommit) { reached.fulfill(); proceed.wait() }
        let pending = Task { try await store.promote(new) }
        await fulfillment(of: [reached], timeout: 5)
        var published: Data?
        do { _ = try await store.publishRoot(for: ticket) { published = $0 }; XCTFail("Old root published during mutation") } catch { }
        XCTAssertNil(published)
        proceed.signal()
        try await pending.value
        let refreshed = try await read(store, ticket: ticket)
        XCTAssertEqual(refreshed, Data("new root".utf8))
        database.close()
        _ = await database.waitUntilClosed()
    }

    func testSynchronousSourceSignalBlocksPublicationBeforeTaskIsScheduled() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: SnapshotTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation)
        let authority = GraphPublicationAuthority { identity }
        let ticket = try authority.beginSession()
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        let store = GraphSnapshotStore(database: database, authority: authority)
        let initial = try await advance(store, ticket: ticket)
        let old = try await store.stage(Data("old root".utf8), for: initial)
        try await store.promote(old)

        // This synchronous call is the observed source event. No generation
        // advance task has been created yet.
        let invalidation = try store.sourceDidChange(for: ticket)
        var published = false
        do { _ = try await store.publishRoot(for: ticket) { _ in published = true }; XCTFail("Old root published") } catch {
            XCTAssertEqual(error as? GraphPublicationError, .stale)
        }
        XCTAssertFalse(published)
        let task = Task { try await store.advanceSourceGeneration(for: invalidation) }
        let next = try await task.value
        let fresh = try await store.stage(Data("fresh root".utf8), for: next)
        try await store.promote(fresh)
        let result = try await read(store, ticket: ticket)
        XCTAssertEqual(result, Data("fresh root".utf8))
        database.close()
        _ = await database.waitUntilClosed()
    }

    func testFailedSourceInvalidationStaysDirtyUntilSuccessfulRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: SnapshotTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: keys.generation)
        let authority = GraphPublicationAuthority { identity }
        let ticket = try authority.beginSession()
        let database = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { true })
        let store = GraphSnapshotStore(database: database, authority: authority)
        let initial = try await advance(store, ticket: ticket)
        let old = try await store.stage(Data("old root".utf8), for: initial)
        try await store.promote(old)
        // Inject a real schema error after the old root has been committed.
        try await database.execute([GraphSQLCommand("DROP TABLE graph_snapshot_sources")])
        do { _ = try await advance(store, ticket: ticket); XCTFail("Invalidation should fail") } catch { }
        var published = false
        do { _ = try await store.publishRoot(for: ticket) { _ in published = true }; XCTFail("Dirty root published") } catch {
            XCTAssertEqual(error as? GraphPublicationError, .stale)
        }
        XCTAssertFalse(published)
        // Restore only this synthetic fixture, then require a newly staged root.
        try await database.execute([
            GraphSQLCommand("CREATE TABLE graph_snapshot_sources (epoch TEXT PRIMARY KEY NOT NULL, generation INTEGER NOT NULL, nonce TEXT NOT NULL)"),
            GraphSQLCommand("INSERT INTO graph_snapshot_sources VALUES (?, 0, ?)", [.text(ticket.storageEpoch), .text("initial")])
        ])
        let generation = try await advance(store, ticket: ticket)
        let fresh = try await store.stage(Data("fresh root".utf8), for: generation)
        try await store.promote(fresh)
        let result = try await read(store, ticket: ticket)
        XCTAssertEqual(result, Data("fresh root".utf8))
        database.close()
        _ = await database.waitUntilClosed()
    }
}
