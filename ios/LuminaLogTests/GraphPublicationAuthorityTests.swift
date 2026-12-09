import Foundation
import CryptoKit
import UIKit
import XCTest
@testable import LuminaLog

private final class PublicationTestSecrets: SecretStore {
    private var items: [String: Data] = [:]
    func data(for account: String) -> Data? { items[account] }
    func set(_ data: Data, for account: String) { items[account] = data }
    func remove(for account: String) { items.removeValue(forKey: account) }
}

@MainActor
final class GraphPublicationAuthorityTests: XCTestCase {
    func testObservedAccountRoundTripInvalidatesOldEpoch() throws {
        let key = UUID()
        var identity: GraphPublicationIdentity? = .init(accountID: "alice", keyGeneration: key)
        let authority = GraphPublicationAuthority { identity }
        let oldAlice = try authority.beginSession()
        identity = .init(accountID: "bob", keyGeneration: UUID())
        authority.accountChanged("bob")
        let bob = try authority.beginSession()
        identity = .init(accountID: "alice", keyGeneration: key)
        authority.accountChanged("alice")
        let newAlice = try authority.beginSession()
        XCTAssertNotEqual(oldAlice, newAlice)
        XCTAssertThrowsError(try authority.validate(oldAlice))
        XCTAssertThrowsError(try authority.validate(bob))
        XCTAssertNoThrow(try authority.validate(newAlice))
    }

    func testDelayedAccountCallbackCannotRestorePriorSession() throws {
        var identity: GraphPublicationIdentity? = .init(accountID: "alice", keyGeneration: UUID())
        let authority = GraphPublicationAuthority { identity }
        let alice = try authority.beginSession()
        identity = .init(accountID: "bob", keyGeneration: UUID())
        authority.accountChanged("bob")
        let bob = try authority.beginSession()
        // An old callback can invalidate the current epoch but cannot restore Alice.
        authority.accountChanged("alice")
        XCTAssertThrowsError(try authority.validate(alice))
        XCTAssertThrowsError(try authority.validate(bob))
        let freshBob = try authority.beginSession()
        XCTAssertNoThrow(try authority.validate(freshBob))
    }

    func testPostCommitIdentityOrKeyChangeSuppressesStagedPublication() throws {
        let key = UUID()
        var identity: GraphPublicationIdentity? = .init(accountID: "alice", keyGeneration: key)
        let authority = GraphPublicationAuthority { identity }
        let stagedBeforeCommit = try authority.beginSession()
        // Simulate a committed derived revision becoming ready to publish only
        // after the key generation changed. No owner data is involved.
        identity = .init(accountID: "alice", keyGeneration: UUID())
        XCTAssertThrowsError(try authority.validate(stagedBeforeCommit))
        let newKeyTicket = try authority.beginSession()
        identity = .init(accountID: "bob", keyGeneration: key)
        XCTAssertThrowsError(try authority.validate(newKeyTicket))
    }

    func testCommittedRevisionCannotPublishAfterObservedAccountSwitch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: PublicationTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        var account: String? = "alice"
        let graph = try GraphDatabase(accountID: "alice", keys: keys, currentAccountID: { account },
                                      directory: directory, protectedDataAvailable: { true })
        let authority = GraphPublicationAuthority {
            guard let account, keys.ownerID == account, keys.currentDataKey != nil else { return nil }
            return GraphPublicationIdentity(accountID: account, keyGeneration: keys.generation)
        }
        let ticket = try authority.beginSession()
        try await graph.execute([
            GraphSQLCommand("CREATE TABLE fixture (value TEXT)"),
            GraphSQLCommand("INSERT INTO fixture VALUES (?)", [.text("synthetic staged value")])
        ])
        let committed = try await graph.query("SELECT value FROM fixture")
        XCTAssertEqual(committed, [[.text("synthetic staged value")]])
        account = "bob"
        authority.accountChanged("bob")
        XCTAssertThrowsError(try authority.validate(ticket))
        graph.close()
        _ = await graph.waitUntilClosed()
    }

    func testLockInvalidatesEpochAndRequiresAvailableKey() throws {
        var identity: GraphPublicationIdentity? = .init(accountID: "alice", keyGeneration: UUID())
        let authority = GraphPublicationAuthority { identity }
        let beforeLock = try authority.beginSession()
        identity = nil
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        XCTAssertThrowsError(try authority.validate(beforeLock))
        XCTAssertThrowsError(try authority.beginSession())
        identity = .init(accountID: "alice", keyGeneration: UUID())
        let afterUnlock = try authority.beginSession()
        XCTAssertNotEqual(beforeLock, afterUnlock)
        XCTAssertThrowsError(try authority.validate(beforeLock))
        XCTAssertNoThrow(try authority.validate(afterUnlock))
    }

    func testLockNotificationInvalidatesTicketEvenIfIdentityHasNotChanged() throws {
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: UUID())
        let authority = GraphPublicationAuthority { identity }
        let ticket = try authority.beginSession()
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        XCTAssertThrowsError(try authority.validate(ticket))
    }

    func testOverlappingMutationsBlockReadsUntilAllFinish() throws {
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: UUID())
        let authority = GraphPublicationAuthority { identity }
        let ticket = try authority.beginSession()
        let first = try authority.testBeginMutation(ticket)
        let second = try authority.testBeginMutation(ticket)
        XCTAssertThrowsError(try authority.testReadVersion(ticket))
        authority.testEndMutation(first)
        XCTAssertThrowsError(try authority.testReadVersion(ticket))
        authority.testEndMutation(second)
        XCTAssertNoThrow(try authority.testReadVersion(ticket))
    }

    func testOlderRefreshCannotClearNewerDirtySource() throws {
        let identity = GraphPublicationIdentity(accountID: "alice", keyGeneration: UUID())
        let authority = GraphPublicationAuthority { identity }
        let ticket = try authority.beginSession()
        let firstInvalidation = try authority.testBeginMutation(ticket, invalidatesSources: true)
        authority.testEndMutation(firstInvalidation)
        let oldRefresh = try authority.testBeginMutation(ticket)
        let newInvalidation = try authority.testBeginMutation(ticket, invalidatesSources: true)
        authority.testEndMutation(newInvalidation)
        authority.testEndMutation(oldRefresh, refreshed: true)
        XCTAssertThrowsError(try authority.testReadVersion(ticket))
        let newRefresh = try authority.testBeginMutation(ticket)
        authority.testEndMutation(newRefresh, refreshed: true)
        XCTAssertNoThrow(try authority.testReadVersion(ticket))
    }
}
