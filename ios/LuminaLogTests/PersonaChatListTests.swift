import XCTest
import CryptoKit
@testable import LuminaLog

/// Persona conversations live in their own collection and merge into the Chats list.
@MainActor
final class PersonaChatListTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func normal(_ id: String, _ title: String, ago: TimeInterval) -> Chat {
        Chat(id: id, userId: MockData.userId, kind: .text, title: title,
             createdAt: t0.addingTimeInterval(-ago), lastMessageAt: t0.addingTimeInterval(-ago))
    }

    private func persona(_ id: String, _ name: String, kind: ChatKind = .text, ago: TimeInterval) -> Chat {
        Chat(id: id, userId: MockData.userId, kind: kind, title: name,
             createdAt: t0.addingTimeInterval(-ago), lastMessageAt: t0.addingTimeInterval(-ago),
             persona: ChatPersona(personaId: "marie-curie", name: name, avatarURL: "https://example.test/a.png"))
    }

    func testMergeOrdersByLastMessageAcrossBothCollections() {
        let merged = ChatListViewModel.merged(
            [normal("n1", "Morning", ago: 100), normal("n2", "Old", ago: 5000)],
            [persona("p1", "Marie Curie", ago: 50), persona("p2", "Sherlock", kind: .voice, ago: 3000)]
        )
        XCTAssertEqual(merged.map(\.id), ["p1", "n1", "p2", "n2"])
    }

    func testPersonaHistoryIncludesOnlySelectedPersonaAndAccountSortedNewestFirst() {
        let old = persona("old", "Marie Curie", ago: 100)
        let call = persona("call", "Marie Curie", kind: .voice, ago: 10)
        var otherPersona = persona("other", "Sherlock", ago: 1)
        otherPersona.persona?.personaId = "sherlock"
        var otherOwner = persona("private", "Marie Curie", ago: 2)
        otherOwner.userId = "different-account"
        let result = PersonaDetailViewModel.history([old, call, otherPersona, otherOwner, normal("plain", "Other", ago: 0)],
                                                    personaID: "marie-curie", userID: MockData.userId)
        XCTAssertEqual(result.map(\.id), ["call", "old"])
        XCTAssertEqual(result.map(\.kind), [.voice, .text])
    }

    func testRowLabelsUsePersonaNameOnlyForPersonaChats() {
        XCTAssertEqual(ChatListViewModel.displayTitle(for: persona("p", "Marie Curie", ago: 1)), "Marie Curie")
        XCTAssertEqual(ChatListViewModel.displayTitle(for: normal("n", "Morning", ago: 1)), "Morning")
        XCTAssertEqual(ChatListViewModel.displayTitle(for: normal("n", "", ago: 1)), "New chat")
        XCTAssertEqual(ChatRoute(chat: persona("p", "Marie Curie", ago: 1)).title, "Marie Curie")
    }

    func testListViewModelShowsBothThroughTheRoutingRepository() async throws {
        let standard = MockChatRepository(chats: [normal("n1", "Morning", ago: 100)], messages: [:])
        let personas = MockChatRepository(chats: [persona("p1", "Marie Curie", ago: 10)], messages: [:])
        let repo = PersonaChatRepository(standard: standard, persona: personas)
        let model = ChatListViewModel(chats: repo)
        await model.start()
        for _ in 0..<50 where model.chats.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.chats.map(\.id), ["p1", "n1"])
        XCTAssertNotNil(model.chats[0].persona)
        XCTAssertNil(model.chats[1].persona)
    }

    func testRepositoryWithoutPersonaStorageLeavesTheListUnchanged() async throws {
        let repo = MockChatRepository(chats: [normal("n1", "A", ago: 10), normal("n2", "B", ago: 20)], messages: [:])
        let model = ChatListViewModel(chats: repo)
        await model.start()
        XCTAssertEqual(model.chats.map(\.id), ["n1", "n2"])
    }

    func testCreatedPersonaChatGoesToThePersonaStoreOnly() async throws {
        let standard = MockChatRepository(chats: [], messages: [:])
        let personas = MockChatRepository(chats: [], messages: [:])
        let repo = PersonaChatRepository(standard: standard, persona: personas)
        let chat = try await repo.createPersonaChat(kind: .text, title: "Marie Curie",
                                                    persona: ChatPersona(personaId: "marie-curie", name: "Marie Curie"))
        XCTAssertNotNil(chat.persona)
        let inStandard = try await standard.fetchAllChatsWithSource().chats
        let inPersona = try await personas.fetchAllChatsWithSource().chats
        XCTAssertTrue(inStandard.isEmpty, "a persona chat must never be written to the normal chats store")
        XCTAssertEqual(inPersona.map(\.id), [chat.id])

        try await repo.appendMessage(ChatMessage(role: .user, text: "hi"), to: chat.id)
        let personaMessages = try await personas.fetchMessages(chatId: chat.id)
        let standardMessages = try await standard.fetchMessages(chatId: chat.id)
        XCTAssertEqual(personaMessages.count, 1)
        XCTAssertTrue(standardMessages.isEmpty)
        let resolved = try await repo.cachedChat(id: chat.id)
        XCTAssertEqual(resolved.persona?.personaId, "marie-curie")
    }

    func testNormalChatsStillRouteToTheNormalStoreAndHideFromPersonaCode() async throws {
        let existing = normal("n1", "Morning", ago: 10)
        let standard = MockChatRepository(chats: [existing], messages: [:])
        let personas = MockChatRepository(chats: [persona("p1", "Marie Curie", ago: 5)], messages: [:])
        let repo = PersonaChatRepository(standard: standard, persona: personas)
        try await repo.appendMessage(ChatMessage(role: .user, text: "hello"), to: "n1")
        let standardMessages = try await standard.fetchMessages(chatId: "n1")
        let personaMessages = try await personas.fetchMessages(chatId: "n1")
        XCTAssertEqual(standardMessages.count, 1)
        XCTAssertTrue(personaMessages.isEmpty)
        // Prior-session and streak code reads this: it must not contain persona chats.
        let visible = try await repo.fetchAllChatsWithSource().chats
        XCTAssertEqual(visible.map(\.id), ["n1"])
        var first: [Chat] = []
        for await list in repo.chats() { first = list; break }
        XCTAssertEqual(first.map(\.id), ["n1"])
    }

    func testCollectionNames() {
        XCTAssertEqual(FirestoreChatRepository.defaultCollectionName, "chats")
        XCTAssertEqual(FirestoreChatRepository.personaCollectionName, "personaChats_dev")
        XCTAssertEqual(FirestoreChatRepository.personaCollectionName, "personaChats" + PersonaConfig.collectionSuffix)
    }

    func testPersonaFieldsRoundTripAndNormalChatDocumentGainsNoKeys() throws {
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        let plain = normal("n1", "Morning", ago: 1)
        let plainData = try plain.firestoreData(cipher: cipher)
        for key in ["personaId", "personaName", "personaAvatarURL", "personaVoiceId", "shareMemories", "shareJournal", "shareBiography"] {
            XCTAssertNil(plainData[key], "normal chat document must not gain \(key)")
        }
        var chat = persona("p1", "Marie Curie", ago: 1)
        chat.persona?.shareJournal = false
        let data = try chat.firestoreData(cipher: cipher)
        XCTAssertEqual(data["personaId"] as? String, "marie-curie")
        XCTAssertEqual(data["shareJournal"] as? Bool, false)
        let decoded = try XCTUnwrap(Chat(documentId: "p1", data: data, cipher: cipher))
        XCTAssertEqual(decoded.persona?.name, "Marie Curie")
        XCTAssertEqual(decoded.persona?.shareJournal, false)
        XCTAssertEqual(decoded.persona?.shareMemories, true)
        XCTAssertNil(try XCTUnwrap(Chat(documentId: "n1", data: plainData, cipher: cipher)).persona)
    }
}
