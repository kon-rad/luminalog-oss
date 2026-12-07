import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import LuminaLog

private final class GraphTestSecrets: SecretStore {
    private var items: [String: Data] = [:]
    func data(for account: String) -> Data? { items[account] }
    func set(_ data: Data, for account: String) { items[account] = data }
    func remove(for account: String) { items.removeValue(forKey: account) }
}

@MainActor
final class GraphDatabaseTests: XCTestCase {
    private func assertFails(_ expected: GraphDatabaseError? = nil,
                             operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected graph operation to fail")
        } catch {
            if let expected { XCTAssertEqual(error as? GraphDatabaseError, expected) }
        }
    }

    func testAccountSwitchAndKeyGenerationRevokeAccessWithoutDeletingData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphTestSecrets())
        let aliceKey = SymmetricKey(size: .bits256)
        keys.install(dek: aliceKey, userId: "alice")
        var account: String? = "alice"
        let graph = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { account },
                                      directory: directory, protectedDataAvailable: { true })
        try await graph.execute([
            GraphSQLCommand("CREATE TABLE fixture (value TEXT)"),
            GraphSQLCommand("INSERT INTO fixture VALUES (?)", [.text("synthetic secret")])
        ])
        let graphDirectory = directory.appendingPathComponent("KnowledgeGraph", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: graphDirectory.path)
        XCTAssertFalse(names.contains { $0.contains("alice") })
        XCTAssertTrue(names.contains { $0.hasSuffix(".sqlite") })
        #if !targetEnvironment(simulator)
        let protection = try FileManager.default.attributesOfItem(atPath: graphDirectory.path)[.protectionKey]
        XCTAssertEqual(protection as? String, FileProtectionType.complete.rawValue)
        #endif
        account = "bob"
        await assertFails(.accountUnavailable) { _ = try await graph.query("SELECT count(*) FROM fixture") }
        account = "alice"
        await assertFails(.closed) { _ = try await graph.query("SELECT count(*) FROM fixture") }
        let didClose = await graph.waitUntilClosed()
        XCTAssertTrue(didClose)
        let reopened = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { account },
                                         directory: directory, protectedDataAvailable: { true })
        let values = try await reopened.query("SELECT value FROM fixture")
        XCTAssertEqual(values, [[.text("synthetic secret")]])
        keys.install(dek: aliceKey, userId: "alice")
        await assertFails(.accountUnavailable) { _ = try await reopened.query("SELECT count(*) FROM fixture") }
    }

    func testLockedStateAndMissingKeyNeverOpenOrDeleteDatabase() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphTestSecrets())
        let key = SymmetricKey(size: .bits256)
        keys.install(dek: key, userId: "alice")
        var unlocked = true
        let graph = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                      directory: directory, protectedDataAvailable: { unlocked })
        try await graph.execute([GraphSQLCommand("CREATE TABLE fixture (value TEXT)")])
        unlocked = false
        await assertFails(.protectedDataUnavailable) { _ = try await graph.query("SELECT count(*) FROM fixture") }
        let didClose = await graph.waitUntilClosed()
        XCTAssertTrue(didClose)
        XCTAssertThrowsError(try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                                directory: directory, protectedDataAvailable: { unlocked }))
        keys.signOut(userId: "alice")
        unlocked = true
        XCTAssertThrowsError(try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                                directory: directory, protectedDataAvailable: { unlocked }))
        keys.install(dek: key, userId: "alice")
        let reopened = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                         directory: directory, protectedDataAvailable: { unlocked })
        let result = try await reopened.query("SELECT count(*) FROM fixture")
        XCTAssertEqual(result, [[.integer(0)]])
    }

    func testLifecycleClosesOnDirectAccountSwitch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let graph = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                      directory: directory, protectedDataAvailable: { true })
        let lifecycle = GraphDatabaseLifecycle()
        try await lifecycle.install(graph)
        lifecycle.accountChanged("alice")
        XCTAssertNotNil(lifecycle.current)
        lifecycle.accountChanged("bob")
        XCTAssertNil(lifecycle.current)
        let didRetire = await lifecycle.waitUntilRetired()
        XCTAssertTrue(didRetire)
        await assertFails(.closed) { _ = try await graph.query("SELECT 1") }
    }

    func testLifecycleRejectsGraphCreatedBeforeAccountSwitch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        var account: String? = "alice"
        let graph = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { account },
                                      directory: directory, protectedDataAvailable: { true })
        let lifecycle = GraphDatabaseLifecycle()
        account = "bob"
        lifecycle.accountChanged("bob")
        await assertFails { try await lifecycle.install(graph) }
        XCTAssertNil(lifecycle.current)
    }

    func testQueriesReturnValuesAndCannotRunAfterClose() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let graph = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                      directory: directory, protectedDataAvailable: { true })
        let openIsClosed = await graph.waitUntilClosed()
        XCTAssertFalse(openIsClosed)
        let values = try await graph.query("SELECT ?, ?", arguments: [.text("fixture"), .integer(1)])
        XCTAssertEqual(values, [[.text("fixture"), .integer(1)]])
        await assertFails(.resultLimitExceeded) {
            _ = try await graph.query("SELECT ?", arguments: [.text("fixture")], byteLimit: 3)
        }
        await assertFails(.resultLimitExceeded) { _ = try await graph.query("SELECT NULL", byteLimit: 100) }
        let manyColumns = "SELECT " + Array(repeating: "NULL", count: 257).joined(separator: ",")
        await assertFails(.resultLimitExceeded) { _ = try await graph.query(manyColumns) }
        try await graph.execute([GraphSQLCommand("CREATE TABLE fixture (id INTEGER PRIMARY KEY)")])
        await assertFails(.unsupportedSQL) { _ = try await graph.query("DELETE FROM fixture RETURNING id") }
        await assertFails(.unsupportedSQL) { _ = try await graph.query("PRAGMA user_version = 1") }
        let quotedSemicolon = try await graph.query("SELECT 'inside;literal'")
        XCTAssertEqual(quotedSemicolon, [[.text("inside;literal")]])
        await assertFails(.unsupportedSQL) { _ = try await graph.query("SELECT 1; PRAGMA writable_schema = ON") }
        await assertFails(.unsupportedSQL) { try await graph.execute([GraphSQLCommand("-- ignored\nCOMMIT")]) }
        await assertFails { _ = try await graph.query("SELECT 1; DELETE FROM fixture") }
        await assertFails(.unsupportedSQL) { try await graph.execute([GraphSQLCommand("COMMIT")]) }
        await assertFails { try await graph.execute([GraphSQLCommand("INSERT INTO fixture VALUES (1); COMMIT")]) }
        await assertFails {
            try await graph.execute([
                GraphSQLCommand("INSERT INTO fixture VALUES (?)", [.integer(1)]),
                GraphSQLCommand("INSERT INTO fixture VALUES (?)", [.integer(1)])
            ])
        }
        let count = try await graph.query("SELECT count(*) FROM fixture")
        XCTAssertEqual(count, [[.integer(0)]])
        graph.close()
        let didClose = await graph.waitUntilClosed()
        XCTAssertTrue(didClose)
        await assertFails(.closed) { _ = try await graph.query("SELECT 1") }
    }

    func testLockNotificationInterruptsActiveSQLiteQuery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        let graph = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                      directory: directory, protectedDataAvailable: { true })
        let active = expectation(description: "SQLite progress proves the query started")
        graph.onNextSQLiteProgress { active.fulfill() }
        let task = Task {
            try await graph.query("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x < 100000000) SELECT sum(x) FROM n")
        }
        await fulfillment(of: [active], timeout: 5)
        let start = Date()
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "Lock must not wait for the whole query")
        do { _ = try await task.value; XCTFail("Lock must not return an in-flight graph result") } catch { }
        let didClose = await graph.waitUntilClosed()
        XCTAssertTrue(didClose)
        await assertFails(.closed) { _ = try await graph.query("SELECT 1") }
    }

    func testRevocationBeforeFirstCommandAndBeforeCommitRollsBack() async throws {
        for stage in [GraphTestStage.beforeFirstCommand, .beforeCommit] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphTestSecrets())
            let key = SymmetricKey(size: .bits256)
            keys.install(dek: key, userId: "alice")
            let graph = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                          directory: directory, protectedDataAvailable: { true })
            try await graph.execute([GraphSQLCommand("CREATE TABLE fixture (value TEXT)")])
            let reached = expectation(description: "transaction reached \(stage)")
            let proceed = DispatchSemaphore(value: 0)
            graph.setTestHook(stage) { reached.fulfill(); proceed.wait() }
            let task = Task { try await graph.execute([GraphSQLCommand("INSERT INTO fixture VALUES (?)", [.text("synthetic")])]) }
            await fulfillment(of: [reached], timeout: 5)
            graph.close()
            proceed.signal()
            do { try await task.value; XCTFail("Revoked write must fail") } catch { }
            let didClose = await graph.waitUntilClosed()
            XCTAssertTrue(didClose)
            let reopened = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { "alice" },
                                             directory: directory, protectedDataAvailable: { true })
            let count = try await reopened.query("SELECT count(*) FROM fixture")
            XCTAssertEqual(count, [[.integer(0)]], "Revoked transaction must roll back")
            reopened.close()
            _ = await reopened.waitUntilClosed()
        }
    }

    func testAccountSwitchSuppressesRowsDuringConversion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        var account: String? = "alice"
        let graph = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { account },
                                      directory: directory, protectedDataAvailable: { true })
        let reached = expectation(description: "row conversion began")
        let proceed = DispatchSemaphore(value: 0)
        graph.setTestHook(.afterReadRow) { reached.fulfill(); proceed.wait() }
        let task = Task { try await graph.query("SELECT ?", arguments: [.text("synthetic private value")]) }
        await fulfillment(of: [reached], timeout: 5)
        account = "bob"
        graph.close()
        proceed.signal()
        do { _ = try await task.value; XCTFail("Private row must not be returned after account switch") } catch { }
        let didClose = await graph.waitUntilClosed()
        XCTAssertTrue(didClose)
    }

    func testReplacementWaitsForAuthorizedCommitAndClosure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: GraphTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        var account: String? = "alice"
        let old = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { account },
                                    directory: directory, protectedDataAvailable: { true })
        let lifecycle = GraphDatabaseLifecycle()
        try await lifecycle.install(old)
        try await old.execute([GraphSQLCommand("CREATE TABLE fixture (id INTEGER)")])
        let reached = expectation(description: "commit is authorized")
        let proceed = DispatchSemaphore(value: 0)
        old.setTestHook(.afterCommitAuthorization) { reached.fulfill(); proceed.wait() }
        let write = Task { try await old.execute([GraphSQLCommand("INSERT INTO fixture VALUES (1)")]) }
        await fulfillment(of: [reached], timeout: 5)
        account = "bob"
        lifecycle.accountChanged("bob")
        keys.install(dek: SymmetricKey(size: .bits256), userId: "bob")
        let replacement = try GraphDatabase(accountID: "bob", keys: keys, currentAccountID: { account },
                                            directory: directory, protectedDataAvailable: { true })
        var didPublish = false
        let install = Task {
            try await lifecycle.install(replacement)
            didPublish = true
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(didPublish)
        XCTAssertNil(lifecycle.current, "Replacement must not publish while old commit/close is pending")
        proceed.signal()
        _ = try? await write.value
        try await install.value
        XCTAssertTrue(lifecycle.current === replacement)
        lifecycle.close()
        _ = await replacement.waitUntilClosed()
    }
}
