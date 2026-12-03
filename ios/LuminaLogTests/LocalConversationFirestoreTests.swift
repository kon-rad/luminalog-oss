import XCTest
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore
@testable import LuminaLog

/// For reconnect and rules checks, run the Auth and Firestore emulators for
/// demo-argo-local on loopback ports 19399 and 19380 using the repository rules,
/// and pass TEST_RUNNER_ARGO_LOCAL_EMULATORS=1 to xcodebuild.
@MainActor
final class LocalConversationFirestoreTests: XCTestCase {
    func testEncryptedOfflineQueueAndCachedReads() async throws {
        try await exerciseQueue(reconnect: false)
    }

    func testReconnectUploadsEncryptedChangesAndSurfacesDeniedWrite() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1",
                          "Requires the local Auth and Firestore emulators")
        try await exerciseQueue(reconnect: true)
    }

    private func exerciseQueue(reconnect: Bool) async throws {
        let options = FirebaseOptions(googleAppID: "1:1234567890:ios:1234567890abcdef", gcmSenderID: "1234567890")
        options.projectID = "demo-argo-local"
        options.apiKey = "test-only-emulator-api-key"
        let name = "LocalQueue-" + UUID().uuidString
        FirebaseApp.configure(name: name, options: options)
        let app = try XCTUnwrap(FirebaseApp.app(name: name))
        let auth = Auth.auth(app: app)
        auth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let owner = EmulatorIdentity()
        if reconnect { owner.currentUserId = try await auth.signInAnonymously().user.uid }
        let uid = try XCTUnwrap(owner.currentUserId)
        let db = Firestore.firestore(app: app)
        let settings = db.settings
        settings.host = "127.0.0.1:19380"
        settings.isSSLEnabled = false
        db.settings = settings
        try await db.disableNetwork()
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: EphemeralSecrets())
        let cipher = try await keys.loadCipher(userId: uid)
        let repo = FirestoreChatRepository(auth: owner, keys: keys, db: db)
        let journals = FirestoreJournalRepository(auth: owner, keys: keys, db: db)
        let entry = JournalEntry(userId: uid, type: .text, title: "Focal title", content: "Focal excerpt")
        db.collection("journals").document(entry.id).setData(try entry.firestoreData(cipher: cipher), completion: { _ in })
        let cached = try await journals.cachedEntries(accountID: uid, focalID: entry.id)
        XCTAssertEqual(cached.map(\.content), ["Focal excerpt"])

        let encouragements = FirestoreEncouragementRepository(auth: owner, keys: keys, db: db)
        let echo = EncouragementMessage(id: "2026-12-03_morning", timeOfDay: .morning, text: "Local reflection",
                                        createdAt: Date(), deliveredAt: nil)
        let echoRef = db.collection("dailyEncouragements").document(uid).collection("messages").document(echo.id)
        echoRef.setData(try echo.firestoreData(cipher: cipher), completion: { _ in })
        let focal = try await encouragements.cachedMirrorFocalText(accountID: uid, id: echo.id)
        XCTAssertTrue(focal?.contains("Local reflection") == true)
        let missing = try await encouragements.cachedMirrorFocalText(accountID: uid, id: "2025-01-01_morning")
        XCTAssertNil(missing)

        let chat = Chat(userId: uid, kind: .text, title: "Local title", journalId: entry.id,
                        journalTitle: "Focal title", localModelID: "fixture-model")
        try await repo.createLocalChat(chat)
        let message = ChatMessage(role: .user, text: "Private turn")
        try await repo.appendLocalMessage(message, to: chat)
        try await repo.appendLocalMessage(message, to: chat)
        try await repo.updateLocalTitle("Updated title", for: chat)
        let parent = db.collection("chats").document(chat.id)
        let child = parent.collection("messages").document(message.id)
        let queued = try await parent.getDocument(source: .cache)
        XCTAssertTrue(queued.metadata.hasPendingWrites)
        XCTAssertNil(queued.data()?["journalTitle"])
        XCTAssertNotNil(queued.data()?["title"] as? [String: Any])
        let restored = try await repo.cachedChat(id: chat.id)
        XCTAssertEqual(restored.title, "Updated title")
        XCTAssertEqual(restored.localModelID, chat.localModelID)
        let messages = try await repo.cachedMessages(for: restored)
        XCTAssertEqual(messages.map(\.id), [message.id])
        XCTAssertEqual(messages.first?.text, message.text)

        if reconnect {
            var hostedCompleted = false
            let hosted = Task {
                _ = try await repo.createChat(kind: .text, title: "Hosted control")
                hostedCompleted = true
            }
            var hostedQueued = false
            for _ in 0..<100 {
                let snapshot = try await db.collection("chats").whereField("userId", isEqualTo: uid).getDocuments(source: .cache)
                hostedQueued = snapshot.documents.contains { $0.data()["localModelID"] == nil && $0.metadata.hasPendingWrites }
                if hostedQueued { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(hostedQueued)
            XCTAssertFalse(hostedCompleted)
            try await db.enableNetwork()
            try await hosted.value
            XCTAssertTrue(hostedCompleted)
            try await db.waitForPendingWrites()
            let remote = try await parent.getDocument(source: .server)
            let remoteMessage = try await child.getDocument(source: .server)
            XCTAssertFalse(remote.metadata.hasPendingWrites)
            XCTAssertEqual(remote.data()?["localModelID"] as? String, chat.localModelID)
            XCTAssertEqual(Chat(documentId: chat.id, data: remote.data() ?? [:], cipher: cipher)?.title, "Updated title")
            XCTAssertNotNil(remoteMessage.data()?["text"] as? [String: Any])
            XCTAssertEqual(ChatMessage(documentId: message.id, data: remoteMessage.data() ?? [:], cipher: cipher)?.text, message.text)
            do {
                try await parent.updateData(["localModelID": FieldValue.delete()])
                XCTFail("Rewriting a local conversation as hosted succeeded")
            } catch {
                XCTAssertEqual((error as NSError).code, FirestoreErrorCode.permissionDenied.rawValue)
            }

            // Rules reject this optimistic parent after reconnect. Its failure
            // must remain visible to the originating UI even after local acceptance.
            try await db.disableNetwork()
            let wrongUID = "fixture-other-user"
            owner.currentUserId = wrongUID
            _ = try await keys.loadCipher(userId: wrongUID)
            let denied = Chat(userId: wrongUID, localModelID: "fixture-model")
            try await repo.createLocalChat(denied)
            try await db.enableNetwork()
            try await db.waitForPendingWrites()
            for _ in 0..<100 where repo.syncStatus.issue(accountID: wrongUID, chatID: denied.id) == nil {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertNotNil(repo.syncStatus.issue(accountID: wrongUID, chatID: denied.id))
            XCTAssertNil(repo.syncStatus.issue(accountID: uid, chatID: denied.id))
        }
        try await db.terminate()
        try await db.clearPersistence()
        _ = await app.delete()
    }
}

private final class EphemeralSecrets: SecretStore {
    private var values: [String: Data] = [:]
    func data(for account: String) -> Data? { values[account] }
    func set(_ data: Data, for account: String) { values[account] = data }
    func remove(for account: String) { values[account] = nil }
}

@MainActor private final class EmulatorIdentity: AuthService {
    var currentUserId: String? = "offline-fixture"
    var currentUserInfo: AuthUserInfo? { nil }
    func authStateStream() -> AsyncStream<String?> { AsyncStream { $0.finish() } }
    func signInWithApple() async throws { throw AuthServiceError.notImplemented("test") }
    func signInWithGoogle() async throws { throw AuthServiceError.notImplemented("test") }
    func signInWithWallet() async throws { throw AuthServiceError.notImplemented("test") }
    func linkWallet() async throws -> String { throw AuthServiceError.notImplemented("test") }
    func signOut() throws { currentUserId = nil }
    func deleteAccount() async throws { currentUserId = nil }
}
