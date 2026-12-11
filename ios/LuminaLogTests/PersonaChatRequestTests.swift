import XCTest
@testable import LuminaLog

private final class PCRTokenProvider: TokenProvider {
    func idToken(forceRefresh: Bool) async throws -> String { "test-token" }
}

private actor CountingSearcher: SemanticIndexCoordinating {
    private(set) var searches = 0
    func indexEntry(id: String, text: String, createdAt: Date) async throws {}
    func removeEntry(id: String) async throws {}
    func backfill(_ entries: [(id: String, text: String, createdAt: Date)]) async throws {}
    func search(query: String, k: Int) async throws -> [String] { searches += 1; return [] }
}

private final class MemoryCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func hit() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

/// What a persona turn sends, and what it must not even gather.
@MainActor
final class PersonaChatRequestTests: XCTestCase {

    private var savedFlag = false
    override func setUp() {
        super.setUp()
        savedFlag = DevFlags.aiModel1
        DevFlags.aiModel1 = true
    }
    override func tearDown() {
        DevFlags.aiModel1 = savedFlag
        super.tearDown()
    }

    private let entry = JournalEntry(id: "e1", userId: MockData.userId, type: .text, title: "Today",
                                     createdAt: Date(), content: "I want to quit my job and write.")

    private func service(chat: Chat, searcher: CountingSearcher, memory: MemoryCalls) -> ProxyAIService {
        let api = ProxyAPIClient(baseURL: URL(string: "https://example.test")!, tokenProvider: PCRTokenProvider(),
                                 session: URLSession(configuration: .ephemeral))
        let profile = UserProfile(id: MockData.userId, displayName: "Konrad", biography: "Builder from Zion.")
        let service = ProxyAIService(
            api: api, journals: MockJournalRepository(entries: [entry]), profiles: MockProfileRepository(profile: profile),
            chats: MockChatRepository(chats: [chat], messages: [:]), coordinator: searcher
        )
        service.memoryContextProvider = { _, _ in memory.hit(); return "Memory: likes cold plunges." }
        return service
    }

    private func personaChat(memories: Bool = true, journal: Bool = true, bio: Bool = true) -> Chat {
        Chat(userId: MockData.userId, kind: .text, title: "Marie Curie",
             persona: ChatPersona(personaId: "marie-curie", name: "Marie Curie",
                                  shareMemories: memories, shareJournal: journal, shareBiography: bio))
    }

    private func json(_ body: some Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any])
    }

    func testPersonaChatSendsPersonaIdAndFlags() async throws {
        let chat = personaChat(memories: true, journal: false, bio: true)
        let svc = service(chat: chat, searcher: CountingSearcher(), memory: MemoryCalls())
        let body = try await svc.buildModel1ChatBody(chat: chat, message: "hello", messageId: nil,
                                                     chats: MockChatRepository(chats: [chat], messages: [:]))
        let sent = try json(body)
        XCTAssertEqual(sent["personaId"] as? String, "marie-curie")
        XCTAssertEqual(sent["shareMemories"] as? Bool, true)
        XCTAssertEqual(sent["shareJournal"] as? Bool, false)
        XCTAssertEqual(sent["shareBiography"] as? Bool, true)
    }

    func testNonPersonaChatBodyHasNoPersonaKeys() async throws {
        let chat = Chat(userId: MockData.userId, kind: .text, title: "Plain")
        let svc = service(chat: chat, searcher: CountingSearcher(), memory: MemoryCalls())
        let body = try await svc.buildModel1ChatBody(chat: chat, message: "hello", messageId: nil,
                                                     chats: MockChatRepository(chats: [chat], messages: [:]))
        let sent = try json(body)
        for key in ["personaId", "shareMemories", "shareJournal", "shareBiography"] {
            XCTAssertNil(sent[key], "\(key) must not appear in a normal chat request")
        }
        let voice = VoiceTurnRequest(chatId: "c", message: "hi", history: [], context: nil, now: "now")
        let voiceJSON = try json(voice)
        for key in ["personaId", "shareMemories", "shareJournal", "shareBiography"] {
            XCTAssertNil(voiceJSON[key], "\(key) must not appear in a normal voice turn")
        }
    }

    func testVoiceTurnCarriesPersonaWhenSet() throws {
        var voice = VoiceTurnRequest(chatId: "c", message: "hi", history: [], context: nil, now: "now")
        voice.applyPersona(personaChat(memories: false).persona)
        let sent = try json(voice)
        XCTAssertEqual(sent["personaId"] as? String, "marie-curie")
        XCTAssertEqual(sent["shareMemories"] as? Bool, false)
    }

    func testEverythingSharedGathersEverything() async throws {
        let chat = personaChat()
        let memory = MemoryCalls()
        let svc = service(chat: chat, searcher: CountingSearcher(), memory: memory)
        let context = try await svc.hostedConversationContext(for: chat, message: "hi", history: [], interview: false)
        XCTAssertEqual(context?.name, "Konrad")
        XCTAssertEqual(context?.bio, "Builder from Zion.")
        XCTAssertEqual(context?.memoryContext, "Memory: likes cold plunges.")
        XCTAssertFalse(context?.todayContext.isEmpty ?? true)
        XCTAssertEqual(memory.value, 1)
    }

    func testFlagsOffMeansNothingIsGathered() async throws {
        let chat = personaChat(memories: false, journal: false, bio: false)
        let memory = MemoryCalls()
        let searcher = CountingSearcher()
        let svc = service(chat: chat, searcher: searcher, memory: memory)
        let context = try await svc.hostedConversationContext(for: chat, message: "hi", history: [], interview: false)
        XCTAssertEqual(memory.value, 0, "memory provider must not even be called")
        let searches = await searcher.searches
        XCTAssertEqual(searches, 0, "no journal retrieval when journal is not shared")
        XCTAssertEqual(context?.name, "")
        XCTAssertEqual(context?.bio, "")
        XCTAssertTrue(context?.profile.isEmpty ?? false)
        XCTAssertNil(context?.memoryContext)
        XCTAssertEqual(context?.todayContext, "")
        XCTAssertEqual(context?.ragContext, "")
        XCTAssertNil(context?.focalEntry)
    }

    func testEachFlagControlsOnlyItsOwnContext() async throws {
        let memoryOnly = personaChat(memories: true, journal: false, bio: false)
        let memory = MemoryCalls()
        let svc = service(chat: memoryOnly, searcher: CountingSearcher(), memory: memory)
        let context = try await svc.hostedConversationContext(for: memoryOnly, message: "hi", history: [], interview: false)
        XCTAssertEqual(memory.value, 1)
        XCTAssertEqual(context?.bio, "")
        XCTAssertEqual(context?.todayContext, "")

        let bioOnly = personaChat(memories: false, journal: false, bio: true)
        let memory2 = MemoryCalls()
        let svc2 = service(chat: bioOnly, searcher: CountingSearcher(), memory: memory2)
        let context2 = try await svc2.hostedConversationContext(for: bioOnly, message: "hi", history: [], interview: false)
        XCTAssertEqual(memory2.value, 0)
        XCTAssertEqual(context2?.bio, "Builder from Zion.")
    }

    func testPersonaMemoriesAreIndependentFromGeneralMemories() async throws {
        var chat = personaChat(memories: false, journal: false, bio: false)
        chat.persona?.sharePersonaMemories = true
        let calls = MemoryCalls()
        let svc = service(chat: chat, searcher: CountingSearcher(), memory: calls)
        svc.personaMemoryContextProvider = { uid, persona, _ in
            XCTAssertEqual(uid, MockData.userId)
            XCTAssertEqual(persona, "marie-curie")
            return "Persona memory: likes chess."
        }
        let body = try await svc.buildModel1ChatBody(chat: chat, message: "hello", messageId: nil,
                                                     chats: MockChatRepository(chats: [chat], messages: [:]))
        let sent = try json(body)
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(sent["shareMemories"] as? Bool, true)
        XCTAssertEqual(sent["memoryContext"] as? String, "Persona memory: likes chess.")
        XCTAssertNil(sent["recentThreads"])
    }

    func testDisabledPersonaMemoryIsNotLoaded() async throws {
        let chat = personaChat(memories: false, journal: false, bio: false)
        let svc = service(chat: chat, searcher: CountingSearcher(), memory: MemoryCalls())
        svc.personaMemoryContextProvider = { _, _, _ in XCTFail("disabled persona memory was read"); return nil }
        let context = try await svc.hostedConversationContext(for: chat, message: "hello", history: [], interview: false)
        XCTAssertNil(context?.memoryContext)
    }

    func testPersonaChatViewModelUsesOpeningLineAndKeepsPersonaTitle() async throws {
        let persona = PersonaFixtures.curie
        let context = PersonaContext(persona: persona, sharing: PersonaSharing())
        let repo = MockChatRepository(chats: [], messages: [:])
        let chat = try await repo.createPersonaChat(kind: .text, title: persona.name, persona: ChatPersona(context))
        let model = ChatViewModel(chatId: chat.id, kind: .text, title: persona.name, chats: repo,
                                  ai: MockAIService(generationDelay: 0, wordDelay: 0), speech: MockSpeechTranscriber(), persona: context)
        await model.start(generateOpening: true)
        for _ in 0..<50 where model.messages.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.messages.first?.text, persona.openingLine)
        XCTAssertEqual(model.messages.first?.role, .assistant)
        XCTAssertEqual(model.persona?.personaId, persona.id)
    }
}
