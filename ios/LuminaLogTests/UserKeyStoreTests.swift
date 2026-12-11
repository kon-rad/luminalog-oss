import XCTest
import CryptoKit
@testable import LuminaLog

private final class InMemorySecretStore: SecretStore {
    private var storage: [String: Data] = [:]
    func data(for account: String) -> Data? { storage[account] }
    func set(_ data: Data, for account: String) { storage[account] = data }
    func remove(for account: String) { storage[account] = nil }
}

private final class StubKeyProvider: KeyProvider {
    let key: Data
    private(set) var fetchCount = 0
    init(key: Data) { self.key = key }
    func fetchDataKey(userId: String) async throws -> Data {
        fetchCount += 1
        return key
    }
}

private actor SuspendedKeyProvider: KeyProvider {
    var pending: CheckedContinuation<Data, Never>?
    func fetchDataKey(userId: String) async throws -> Data {
        await withCheckedContinuation { pending = $0 }
    }
    func finish() { pending?.resume(returning: Data(repeating: 1, count: 32)); pending = nil }
}

@MainActor
final class UserKeyStoreTests: XCTestCase {

    private let rawKey = Data((0..<32).map { _ in UInt8.random(in: 0...255) })

    func testGenerationObserversFireSynchronouslyAndCanBeRemoved() {
        let store = UserKeyStore(provider: StubKeyProvider(key: rawKey), secrets: InMemorySecretStore())
        var changes = 0
        let token = store.observeGeneration { changes += 1 }
        store.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        XCTAssertEqual(changes, 1)
        store.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        XCTAssertEqual(changes, 2, "Replacing the same account's key must revoke old views")
        store.signOut(userId: "alice")
        XCTAssertEqual(changes, 3)
        store.removeGenerationObserver(token)
        store.install(dek: SymmetricKey(size: .bits256), userId: "bob")
        XCTAssertEqual(changes, 3)
    }

    func testGenerationObserverCannotAccessReplacedOrSignedOutKey() {
        let store = UserKeyStore(provider: StubKeyProvider(key: rawKey), secrets: InMemorySecretStore())
        store.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        var observedRevokedStates = 0
        let token = store.observeGeneration {
            XCTAssertNil(store.ownerID)
            XCTAssertNil(store.currentCipher)
            XCTAssertNil(store.currentDataKey)
            observedRevokedStates += 1
        }
        store.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        store.signOut(userId: "alice")
        XCTAssertEqual(observedRevokedStates, 2)
        store.removeGenerationObserver(token)
    }

    func testReentrantInstallCannotBeOverwrittenByOuterInstall() {
        let store = UserKeyStore(provider: StubKeyProvider(key: rawKey), secrets: InMemorySecretStore())
        var entered = false
        let token = store.observeGeneration {
            guard !entered else { return }
            entered = true
            store.install(dek: SymmetricKey(size: .bits256), userId: "bob")
        }
        store.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        XCTAssertEqual(store.ownerID, "bob")
        store.removeGenerationObserver(token)
    }

    func testReentrantInstallCancelsOuterLoad() async {
        let store = UserKeyStore(provider: StubKeyProvider(key: rawKey), secrets: InMemorySecretStore())
        var entered = false
        let token = store.observeGeneration {
            guard !entered else { return }
            entered = true
            store.install(dek: SymmetricKey(size: .bits256), userId: "bob")
        }
        do {
            _ = try await store.loadCipher(userId: "alice")
            XCTFail("Reentrant key replacement must cancel the older load")
        } catch is CancellationError { } catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(store.ownerID, "bob")
        store.removeGenerationObserver(token)
    }

    func testReentrantSameAccountInstallSurvivesOuterSignOut() {
        let secrets = InMemorySecretStore()
        let store = UserKeyStore(provider: StubKeyProvider(key: rawKey), secrets: secrets)
        store.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        var entered = false
        let token = store.observeGeneration {
            guard !entered else { return }
            entered = true
            store.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        }
        store.signOut(userId: "alice")
        XCTAssertEqual(store.ownerID, "alice")
        XCTAssertNotNil(secrets.data(for: "dek.alice"))
        store.removeGenerationObserver(token)
    }

    func testReentrantSignOutCancelsIncomingAccountInstall() {
        let secrets = InMemorySecretStore()
        let store = UserKeyStore(provider: StubKeyProvider(key: rawKey), secrets: secrets)
        store.install(dek: SymmetricKey(size: .bits256), userId: "alice")
        var entered = false
        let token = store.observeGeneration {
            guard !entered else { return }
            entered = true
            store.signOut(userId: "bob")
        }
        store.install(dek: SymmetricKey(size: .bits256), userId: "bob")
        XCTAssertNil(store.ownerID)
        XCTAssertNil(store.currentCipher)
        XCTAssertNil(secrets.data(for: "dek.bob"))
        store.removeGenerationObserver(token)
    }

    func testLoadFetchesAndCachesInSecretStore() async throws {
        let secrets = InMemorySecretStore()
        let provider = StubKeyProvider(key: rawKey)
        let store = UserKeyStore(provider: provider, secrets: secrets)

        let cipher = try await store.loadCipher(userId: "user-1")
        let envelope = try cipher.encrypt("hi", context: "c")
        XCTAssertEqual(try cipher.decrypt(envelope, context: "c"), "hi")
        XCTAssertEqual(provider.fetchCount, 1)
        XCTAssertNotNil(secrets.data(for: "dek.user-1"))
    }

    func testSecondLoadUsesSecretStoreNotProvider() async throws {
        let secrets = InMemorySecretStore()
        let provider = StubKeyProvider(key: rawKey)

        _ = try await UserKeyStore(provider: provider, secrets: secrets).loadCipher(userId: "user-1")
        // Fresh store instance, same secret store: must not hit the provider again.
        _ = try await UserKeyStore(provider: provider, secrets: secrets).loadCipher(userId: "user-1")
        XCTAssertEqual(provider.fetchCount, 1)
    }

    func testDirectAccountSwitchDoesNotReusePreviousKey() async throws {
        let store = UserKeyStore(provider: MockKeyProvider(), secrets: InMemorySecretStore())
        let alice = try await store.loadCipher(userId: "alice")
        let encrypted = try alice.encrypt("sample", context: "test")
        let bob = try await store.loadCipher(userId: "bob")
        XCTAssertEqual(store.ownerID, "bob")
        XCTAssertThrowsError(try bob.decrypt(encrypted, context: "test"))
        store.signOut(userId: "alice")
        XCTAssertEqual(store.ownerID, "bob")
    }

    func testLateProviderCompletionCannotReplaceInstalledAccount() async throws {
        let provider = SuspendedKeyProvider()
        let secrets = InMemorySecretStore()
        let store = UserKeyStore(provider: provider, secrets: secrets)
        let task = Task { try await store.loadCipher(userId: "alice") }
        while await provider.pending == nil { await Task.yield() }
        store.install(dek: SymmetricKey(size: .bits256), userId: "bob")
        await provider.finish()
        do {
            _ = try await task.value
            XCTFail("Accepted a stale provider response")
        } catch is CancellationError {}
        XCTAssertEqual(store.ownerID, "bob")
        XCTAssertNil(secrets.data(for: "dek.alice"))
    }

    func testCurrentCipherNilBeforeLoad() {
        let store = UserKeyStore(provider: StubKeyProvider(key: rawKey),
                                 secrets: InMemorySecretStore())
        XCTAssertNil(store.currentCipher)
    }

    func testCurrentCipherAvailableAfterLoad() async throws {
        let store = UserKeyStore(provider: StubKeyProvider(key: rawKey),
                                 secrets: InMemorySecretStore())
        _ = try await store.loadCipher(userId: "user-1")
        XCTAssertNotNil(store.currentCipher)
        XCTAssertNotNil(store.currentDataKey)
    }

    func testSignOutClearsKey() async throws {
        let secrets = InMemorySecretStore()
        let store = UserKeyStore(provider: StubKeyProvider(key: rawKey), secrets: secrets)
        _ = try await store.loadCipher(userId: "user-1")
        store.signOut(userId: "user-1")
        XCTAssertNil(store.currentCipher)
        XCTAssertNil(secrets.data(for: "dek.user-1"))
    }
}
