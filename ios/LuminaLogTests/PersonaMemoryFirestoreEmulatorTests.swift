import CryptoKit
import FirebaseAuth
import FirebaseCore
import FirebaseFirestore
import Foundation
import XCTest
@testable import LuminaLog

/// Synthetic accounts and data only. Requires local Auth and Firestore emulators.
@MainActor final class PersonaMemoryFirestoreEmulatorTests: XCTestCase {
    func testAuthenticatedCallToEncryptedStorageAndRecall() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ARGO_LOCAL_EMULATORS"] == "1", "Requires local Auth and Firestore emulators")
        let name = "PersonaMemory-" + UUID().uuidString
        let options = FirebaseOptions(googleAppID: "1:1234567890:ios:1234567890abcdef", gcmSenderID: "1234567890")
        options.projectID = "demo-argo-local"
        options.apiKey = "test-only-emulator-api-key"
        FirebaseApp.configure(name: name, options: options)
        let app = try XCTUnwrap(FirebaseApp.app(name: name))
        let firebaseAuth = Auth.auth(app: app)
        firebaseAuth.useEmulator(withHost: "127.0.0.1", port: 19399)
        let db = Firestore.firestore(app: app)
        let settings = db.settings
        settings.host = "127.0.0.1:19380"
        settings.isSSLEnabled = false
        db.settings = settings
        let uid = try await firebaseAuth.signInAnonymously().user.uid
        let auth = PersonaEmulatorIdentity(uid: uid)
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: PersonaEmulatorSecrets())
        _ = try await keys.loadCipher(userId: uid)
        let chats = FirestoreChatRepository(auth: auth, keys: keys, media: MockMediaUploader(), db: db,
                                           collectionName: FirestoreChatRepository.personaCollectionName)
        let persona = ChatPersona(personaId: "curie", name: "Curie", sharePersonaMemories: true)
        let chat = try await chats.createPersonaChat(kind: .voice, title: "Curie", persona: persona)
        let message = ChatMessage(role: .user, text: "I enjoy playing chess.")
        try await chats.appendMessage(message, to: chat.id)
        let history = try await chats.fetchMessages(chatId: chat.id)
        let repository = PersonaMemoryRepository(auth: auth, keys: keys, db: db)
        let extractor = PersonaEmulatorExtractor()
        let service = PersonaMemoryService(store: repository, extractor: extractor, auth: auth, keys: keys,
                                           consent: { true }, sharingEnabled: { _, _ in true })
        try await service.extract(chat: chat, messages: history)
        let context = try await service.context(accountID: uid, personaID: "curie", query: "chess")
        XCTAssertTrue(context?.contains("chess") ?? false)
        let otherContext = try await service.context(accountID: uid, personaID: "other", query: "chess")
        XCTAssertNil(otherContext)
        let raw = try await db.collection("personaMemories").document(uid).collection("personas").document("curie").collection("memories").getDocuments()
        XCTAssertEqual(raw.documents.count, 1)
        XCTAssertFalse(String(describing: raw.documents.first?.data() ?? [:]).contains("chess"))

        // A second device has started deleting the source. A delayed extraction
        // must not commit a memory after the shared deletion marker is set.
        let deleting = try await chats.createPersonaChat(kind: .voice, title: "Curie", persona: persona)
        let deletedMessage = ChatMessage(role: .user, text: "I am learning violin.")
        try await chats.appendMessage(deletedMessage, to: deleting.id)
        let deletingHistory = try await chats.fetchMessages(chatId: deleting.id)
        extractor.statement = "You are learning violin."
        try await chats.markPersonaMemoryDeleting(chatID: deleting.id)
        do {
            try await service.extract(chat: deleting, messages: deletingHistory)
            XCTFail("Extraction committed after source deletion began")
        } catch { }
        let afterFence = try await service.context(accountID: uid, personaID: "curie")
        XCTAssertFalse(afterFence?.contains("violin") ?? true)

        try await service.removeSource(chat: chat)
        let afterDelete = try await service.context(accountID: uid, personaID: "curie")
        XCTAssertNil(afterDelete)
        // Independent devices deleting both sources must not restore either one.
        let first = try await chats.createPersonaChat(kind: .voice, title: "Curie", persona: persona)
        let second = try await chats.createPersonaChat(kind: .voice, title: "Curie", persona: persona)
        var shared = PersonaMemory(id: UUID().uuidString, statement: "Shared memory", sourceChatID: first.id, createdAt: Date())
        shared.sourceChatIDs = [first.id, second.id]
        try await repository.save(shared, accountID: uid, personaID: "curie")
        try await chats.markPersonaMemoryDeleting(chatID: first.id)
        try await chats.markPersonaMemoryDeleting(chatID: second.id)
        let secondService = PersonaMemoryService(store: repository, extractor: extractor, auth: auth, keys: keys,
                                                 consent: { true }, sharingEnabled: { _, _ in true })
        async let removeFirst: Void = service.removeSource(chat: first)
        async let removeSecond: Void = secondService.removeSource(chat: second)
        _ = try await (removeFirst, removeSecond)
        let afterConcurrentCleanup = try await service.memories(accountID: uid, personaID: "curie")
        XCTAssertTrue(afterConcurrentCleanup.isEmpty)
        try await db.terminate()
        _ = await app.delete()
    }
}

private final class PersonaEmulatorExtractor: UserFactExtracting {
    var statement = "You enjoy chess."
    func extractUserFacts(_ request: UserFactsRequest) async throws -> UserFactsResponse {
        guard request.personaId == "curie", let entry = request.entries.first else { throw AIServiceError.unavailable }
        let raw = try JSONSerialization.data(withJSONObject: ["model": "synthetic", "ops": [["op": "add", "category": "interest", "statement": statement, "evidence": [entry.id]]]])
        return try JSONDecoder().decode(UserFactsResponse.self, from: raw)
    }
}
private final class PersonaEmulatorSecrets: SecretStore {
    private var values: [String: Data] = [:]
    func data(for account: String) -> Data? { values[account] }
    func set(_ data: Data, for account: String) { values[account] = data }
    func remove(for account: String) { values.removeValue(forKey: account) }
}
@MainActor private final class PersonaEmulatorIdentity: AuthService {
    var currentUserId: String?
    init(uid: String) { currentUserId = uid }
    var currentUserInfo: AuthUserInfo? { nil }
    func authStateStream() -> AsyncStream<String?> { AsyncStream { $0.yield(currentUserId) } }
    func signInWithApple() async throws { throw AuthServiceError.notImplemented("fixture") }
    func signInWithGoogle() async throws { throw AuthServiceError.notImplemented("fixture") }
    func signInWithWallet() async throws { throw AuthServiceError.notImplemented("fixture") }
    func signIn(email: String, password: String) async throws { throw AuthServiceError.notImplemented("fixture") }
    func createAccount(email: String, password: String) async throws { throw AuthServiceError.notImplemented("fixture") }
    func sendPasswordReset(email: String) async throws { throw AuthServiceError.notImplemented("fixture") }
    func linkWallet() async throws -> String { throw AuthServiceError.notImplemented("fixture") }
    func signOut() throws { currentUserId = nil }
    func deleteAccount() async throws { currentUserId = nil }
}
