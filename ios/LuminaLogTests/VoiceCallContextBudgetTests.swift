import XCTest
@testable import LuminaLog

/// Fixed-token provider so `ProxyAPIClient` can build authed requests offline.
private final class VCCBStubTokenProvider: TokenProvider {
    func idToken(forceRefresh: Bool) async throws -> String { "test-token" }
}

/// `SemanticIndexCoordinating` stand-in whose `search` never resolves within the
/// test's lifetime: standing in for a stalled/slow `/v1/rag/search` round trip
/// (server cold start, poor cellular connectivity, etc).
private actor HangingSearcher: SemanticIndexCoordinating {
    private(set) var searches = 0
    private(set) var cancellations = 0
    func indexEntry(id: String, text: String, createdAt: Date) async throws {}
    func removeEntry(id: String) async throws {}
    func backfill(_ entries: [(id: String, text: String, createdAt: Date)]) async throws {}
    func search(query: String, k: Int) async throws -> [String] {
        searches += 1
        do {
            try await Task.sleep(nanoseconds: 10_000_000_000)
        } catch {
            cancellations += 1
            throw error
        }
        return []
    }
}

/// Regression coverage for the "chat/call with this entry has no context" bug:
/// `voiceCallContext` bundles a fast, local-only focal-entry lookup together with a
/// network round trip (`coordinator.search`) that ranks PAST entries for RAG. Before
/// the fix, a stalled search blocked the whole function, and the voice call service's
/// outer 3s all-or-nothing timeout then discarded the ALREADY-COMPUTED focal entry
/// along with the slow RAG context. The focal entry must survive a hung search.
@MainActor
final class VoiceCallContextBudgetTests: XCTestCase {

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

    func testFocalEntryIsReturnedPromptlyEvenWhenSemanticSearchHangs() async throws {
        let focal = JournalEntry(
            id: "today-1", userId: "u1", type: .text, title: "Morning Pages",
            createdAt: Date(), content: "Today I decided to finally ship the thing."
        )
        let api = ProxyAPIClient(
            baseURL: URL(string: "https://example.test")!,
            tokenProvider: VCCBStubTokenProvider(),
            session: URLSession(configuration: .ephemeral)
        )
        let chat = Chat(userId: focal.userId, kind: .voice, journalId: focal.id)
        let service = ProxyAIService(
            api: api,
            journals: MockJournalRepository(entries: [focal]),
            profiles: MockProfileRepository(),
            chats: MockChatRepository(chats: [chat], messages: [:]), coordinator: HangingSearcher()
        )

        let start = Date()
        let context = try await service.hostedConversationContext(for: chat, message: nil, history: [], interview: false)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(
            elapsed, 3,
            "a hung past-entries semantic search must not block context assembly for as long as the outer call-start timeout"
        )
        XCTAssertEqual(
            context?.focalEntry, focal.content,
            "the focal entry (fast, local, no network needed) must survive a stalled RAG search"
        )
    }

    func testStoredLocalChatRefusesHostedTextAndVoiceContextBeforeRetrieval() async {
        let chat = Chat(userId: "owner", localModelID: "")
        let service = ProxyAIService(
            api: ProxyAPIClient(baseURL: URL(string: "https://example.invalid")!,
                                tokenProvider: VCCBStubTokenProvider()),
            journals: MockJournalRepository(entries: []), profiles: MockProfileRepository(),
            chats: MockChatRepository(chats: [chat], messages: [:]), coordinator: HangingSearcher()
        )
        do {
            for try await _ in service.streamChatReply(chatId: chat.id, message: "private") {}
            XCTFail("Hosted text stream accepted a local chat")
        } catch { XCTAssertEqual(error as? LocalConversationError, .hostedUnavailable) }
        do {
            _ = try await service.hostedConversationContext(for: chat, message: nil, history: [], interview: false)
            XCTFail("Hosted voice retrieval accepted a local chat")
        } catch { XCTAssertEqual(error as? LocalConversationError, .hostedUnavailable) }
    }

    func testSlowSearchCancelsOncePerTurnAndKeepsMatchedPassageFromDeepInEntry() async throws {
        let journal = JournalEntry(userId: "owner", type: .text, title: "Workshop",
                                   content: String(repeating: "Packing materials. ", count: 95) + "The violin is named Lark.")
        let chat = Chat(userId: "owner")
        let searcher = HangingSearcher()
        let service = ProxyAIService(api: ProxyAPIClient(baseURL: URL(string: "https://example.invalid")!,
                                                         tokenProvider: VCCBStubTokenProvider()),
                                     journals: MockJournalRepository(entries: [journal]), profiles: MockProfileRepository(),
                                     chats: MockChatRepository(chats: [chat], messages: [:]), coordinator: searcher)
        for _ in 0..<2 {
            let context = try await service.hostedConversationContext(for: chat, message: "violin", history: [], interview: false)
            XCTAssertTrue(context?.ragContext.contains("named Lark") == true)
        }
        let searches = await searcher.searches
        XCTAssertEqual(searches, 2)
        // Cancelling a sleeping task can complete a scheduler turn after the fallback returns.
        for _ in 0..<100 where await searcher.cancellations != 2 { await Task.yield() }
        let cancellations = await searcher.cancellations
        XCTAssertEqual(cancellations, 2)
    }

    func testHostedTextAndVoiceAssembleTheSameEvidenceForFollowUp() async throws {
        var profile = MockData.profile
        profile.biography = "I restore violins."
        let today = JournalEntry(userId: profile.id, type: .text, title: "Bench", content: "Carved the bridge.")
        let old = JournalEntry(userId: profile.id, type: .text, title: "Violin",
                               createdAt: Date(timeIntervalSinceNow: -86400), content: "The violin is called Lark.")
        let linkedChat = Chat(userId: profile.id, kind: .text, journalId: today.id)
        let voice = Chat(userId: profile.id, kind: .voice, journalId: today.id)
        let earlier = Chat(userId: profile.id, title: "Workshop")
        let heard = ChatMessage(role: .assistant, text: "How is the violin?")
        let past = ChatMessage(role: .user, text: "The violin uses spruce.")
        let query = "What did I name it?"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BodyCapturingURLProtocol.self]
        let api = ProxyAPIClient(baseURL: URL(string: "https://example.test")!, tokenProvider: VCCBStubTokenProvider(),
                                 session: URLSession(configuration: config))
        let service = ProxyAIService(
            api: api, journals: MockJournalRepository(entries: [old, today]),
            profiles: MockProfileRepository(profile: profile),
            chats: MockChatRepository(chats: [linkedChat, voice, earlier], messages: [linkedChat.id: [heard], earlier.id: [past]])
        )
        service.memoryContextProvider = { words, _ in
            guard words?.contains(heard.text) == true, words?.contains(query) == true else { return nil }
            return "continuing memory"
        }
        BodyCapturingURLProtocol.lastBody = nil
        defer { BodyCapturingURLProtocol.lastBody = nil }
        for try await _ in service.streamChatReply(chatId: linkedChat.id, message: query) {}
        let data = try XCTUnwrap(BodyCapturingURLProtocol.lastBody)
        let textBody = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let context = try await service.hostedConversationContext(for: voice, message: query, history: [heard], interview: false)
        let call = VoiceTurnRequest(chatId: voice.id, message: query, history: [heard], context: context,
                                    now: "now")
        XCTAssertEqual(call.message, textBody["message"] as? String)
        XCTAssertEqual(call.history.map(\.content), (textBody["history"] as? [[String: String]])?.compactMap { $0["content"] })
        XCTAssertEqual(call.bio, profile.biography)
        XCTAssertEqual(call.bio, textBody["bio"] as? String)
        XCTAssertEqual(call.profile, textBody["profile"] as? [String: String])
        XCTAssertEqual(call.memoryContext, "continuing memory")
        XCTAssertEqual(call.memoryContext, textBody["memoryContext"] as? String)
        XCTAssertEqual(call.focalEntry, today.content)
        XCTAssertEqual(call.focalEntry, textBody["focalEntry"] as? String)
        XCTAssertEqual(call.todayContext, textBody["todayContext"] as? String)
        XCTAssertEqual(call.recentThreads, textBody["recentThreads"] as? String)
        XCTAssertEqual(call.ragContext, textBody["journalContext"] as? String)
        XCTAssertTrue(call.ragContext?.contains(old.content) == true)
        XCTAssertTrue(call.ragContext?.contains(past.text) == true)
    }

    func testInvalidatedLoginDiscardsPreviouslyReadContextEvenIfTheUIDReturns() async throws {
        let chat = Chat(userId: "owner")
        let service = ProxyAIService(api: ProxyAPIClient(baseURL: URL(string: "https://example.invalid")!,
                                                         tokenProvider: VCCBStubTokenProvider()),
                                     journals: MockJournalRepository(entries: []), profiles: MockProfileRepository(),
                                     chats: MockChatRepository(chats: [chat], messages: [:]))
        var revision = 1
        service.conversationAccountGuard = { _ in
            let captured = revision
            return { if revision != captured { throw AIModelSettingsError.accountChanged } }
        }
        service.memoryContextProvider = { _, _ in
            revision += 1
            return "earlier login"
        }
        do {
            _ = try await service.hostedConversationContext(for: chat, message: "recall", history: [], interview: false)
            XCTFail("A turn returned plaintext from an invalidated login")
        } catch AIModelSettingsError.accountChanged {}
    }

    func testMirrorChatUsesTheMirrorAsFocalContext() async throws {
        let api = ProxyAPIClient(
            baseURL: URL(string: "https://example.test")!,
            tokenProvider: VCCBStubTokenProvider(),
            session: URLSession(configuration: .ephemeral)
        )
        let chat = Chat(userId: "u1", kind: .voice, title: "Voice call", mirrorId: "2026-10-03_morning")
        let service = ProxyAIService(
            api: api,
            journals: MockJournalRepository(entries: []),
            profiles: MockProfileRepository(),
            chats: MockChatRepository(chats: [chat], messages: [:]),
            coordinator: HangingSearcher()
        )
        service.mirrorFocalProvider = { id in "MIRROR BLOCK for \(id)" }

        let context = try await service.hostedConversationContext(for: chat, message: nil, history: [], interview: false)
        XCTAssertEqual(context?.focalEntry, "MIRROR BLOCK for 2026-10-03_morning")
    }
}
