import CryptoKit
import XCTest
@testable import LuminaLog

private final class PersonaTestSecrets: SecretStore {
    private var items: [String: Data] = [:]
    func data(for account: String) -> Data? { items[account] }
    func set(_ data: Data, for account: String) { items[account] = data }
    func remove(for account: String) { items.removeValue(forKey: account) }
}

@MainActor private final class PersonaTestStore: PersonaMemoryStoring {
    var records: [String: [PersonaMemory]] = [:]
    var checkpoints: [String: [String: Int64]] = [:]
    private func scope(_ uid: String, _ persona: String) -> String { uid + "/" + persona }
    func all(accountID: String, personaID: String) async throws -> [PersonaMemory] { records[scope(accountID, personaID)] ?? [] }
    func save(_ memory: PersonaMemory, accountID: String, personaID: String) async throws {
        let key = scope(accountID, personaID)
        records[key, default: []].removeAll { $0.id == memory.id }
        records[key, default: []].append(memory)
    }
    func saveExtracted(_ memory: PersonaMemory, sourceChatID: String, accountID: String, personaID: String) async throws {
        try await save(memory, accountID: accountID, personaID: personaID)
    }
    func delete(memoryID: String, accountID: String, personaID: String) async throws { records[scope(accountID, personaID), default: []].removeAll { $0.id == memoryID } }
    func progress(accountID: String, personaID: String) async throws -> [String: Int64] { checkpoints[scope(accountID, personaID)] ?? [:] }
    func saveProgress(_ progress: [String: Int64], accountID: String, personaID: String) async throws { checkpoints[scope(accountID, personaID)] = progress }
}

private final class PersonaTestExtractor: UserFactExtracting {
    var calls = 0
    var shouldFail = false
    func extractUserFacts(_ request: UserFactsRequest) async throws -> UserFactsResponse {
        calls += 1
        if shouldFail { shouldFail = false; throw AIServiceError.unavailable }
        let id = request.entries[0].id
        let raw = try JSONSerialization.data(withJSONObject: ["ops": [["op": "add", "category": "interest", "statement": "You enjoy chess.", "evidence": [id]]], "model": "test"])
        return try JSONDecoder().decode(UserFactsResponse.self, from: raw)
    }
}

@MainActor final class PersonaMemoryServiceTests: XCTestCase {
    func testEndOfCallStoresScopedMemoryAndDoesNotRepeatSameRevision() async throws {
        let auth = MockAuthService(signedIn: true)
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: PersonaTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: MockData.userId)
        let store = PersonaTestStore(), extractor = PersonaTestExtractor()
        let service = PersonaMemoryService(store: store, extractor: extractor, auth: auth, keys: keys, consent: { true }, sharingEnabled: { _, _ in true })
        let chat = Chat(id: "call1", userId: MockData.userId, kind: .voice, title: "Curie", persona: ChatPersona(personaId: "curie", name: "Curie"))
        let messages = [ChatMessage(role: .user, text: "I enjoy playing chess.")]
        try await service.extract(chat: chat, messages: messages)
        try await service.extract(chat: chat, messages: messages)
        XCTAssertEqual(extractor.calls, 1)
        let recalled = try await service.context(accountID: MockData.userId, personaID: "curie")
        XCTAssertTrue(recalled?.contains("chess") ?? false)
        let other = try await service.context(accountID: MockData.userId, personaID: "other")
        XCTAssertNil(other)
        try await service.removeSource(chat: chat)
        let removed = try await service.context(accountID: MockData.userId, personaID: "curie")
        XCTAssertNil(removed)
    }

    func testFailedExtractionCanBeRetried() async throws {
        let auth = MockAuthService(signedIn: true)
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: PersonaTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: MockData.userId)
        let store = PersonaTestStore(), extractor = PersonaTestExtractor()
        extractor.shouldFail = true
        let service = PersonaMemoryService(store: store, extractor: extractor, auth: auth, keys: keys, consent: { true }, sharingEnabled: { _, _ in true })
        let chat = Chat(id: "call2", userId: MockData.userId, kind: .voice, persona: ChatPersona(personaId: "curie", name: "Curie"))
        let messages = [ChatMessage(role: .user, text: "I play chess.")]
        do { try await service.extract(chat: chat, messages: messages); XCTFail("expected failure") } catch {}
        try await service.extract(chat: chat, messages: messages)
        XCTAssertEqual(extractor.calls, 2)
        let context = try await service.context(accountID: MockData.userId, personaID: "curie")
        XCTAssertTrue(context?.contains("chess") ?? false)
    }

    func testRecallRanksCurrentTopicAheadOfOtherMemories() async throws {
        let auth = MockAuthService(signedIn: true)
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: PersonaTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: MockData.userId)
        let store = PersonaTestStore()
        let service = PersonaMemoryService(store: store, extractor: PersonaTestExtractor(), auth: auth, keys: keys, consent: { true }, sharingEnabled: { _, _ in true })
        for (index, text) in ["You enjoy chess.", "You are learning violin.", "You enjoy hiking.", "You drink tea."].enumerated() {
            try await store.save(PersonaMemory(id: "m\(index)", statement: text, sourceChatID: "c", createdAt: Date()), accountID: MockData.userId, personaID: "curie")
        }
        let context = try await service.context(accountID: MockData.userId, personaID: "curie", query: "violin practice")
        XCTAssertTrue(context?.contains("violin") ?? false)
        XCTAssertEqual(context?.components(separatedBy: "\n").count, 4)
    }

    func testDeletedMemoryIsNotRecreatedByLaterExtraction() async throws {
        let auth = MockAuthService(signedIn: true)
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: PersonaTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: MockData.userId)
        let store = PersonaTestStore(), extractor = PersonaTestExtractor()
        let service = PersonaMemoryService(store: store, extractor: extractor, auth: auth, keys: keys, consent: { true }, sharingEnabled: { _, _ in true })
        let persona = ChatPersona(personaId: "curie", name: "Curie")
        let first = Chat(id: "one", userId: MockData.userId, kind: .voice, persona: persona)
        let messages = [ChatMessage(role: .user, text: "I enjoy chess.")]
        try await service.extract(chat: first, messages: messages)
        let stored = try await service.memories(accountID: MockData.userId, personaID: "curie")
        try await service.delete(memory: try XCTUnwrap(stored.first), accountID: MockData.userId, personaID: "curie")
        let second = Chat(id: "two", userId: MockData.userId, kind: .voice, persona: persona)
        try await service.extract(chat: second, messages: messages)
        let remaining = try await service.memories(accountID: MockData.userId, personaID: "curie")
        XCTAssertTrue(remaining.isEmpty)
    }

    func testDisabledSharingDoesNotCallModel() async throws {
        let auth = MockAuthService(signedIn: true)
        let keys = UserKeyStore(provider: MockKeyProvider(), secrets: PersonaTestSecrets())
        keys.install(dek: SymmetricKey(size: .bits256), userId: MockData.userId)
        let extractor = PersonaTestExtractor()
        let service = PersonaMemoryService(store: PersonaTestStore(), extractor: extractor, auth: auth, keys: keys, consent: { true }, sharingEnabled: { _, _ in false })
        let chat = Chat(userId: MockData.userId, kind: .voice, persona: ChatPersona(personaId: "curie", name: "Curie"))
        try await service.extract(chat: chat, messages: [ChatMessage(role: .user, text: "I play chess.")])
        XCTAssertEqual(extractor.calls, 0)
    }
}
