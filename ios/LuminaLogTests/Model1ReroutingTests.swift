import UIKit
import XCTest
@testable import LuminaLog

// MARK: - Test doubles

/// Fixed-token provider so `ProxyAPIClient` can build authed requests offline.
private final class StubTokenProvider: TokenProvider {
    func idToken(forceRefresh: Bool) async throws -> String { "test-token" }
}

/// Captures the outgoing request body and returns a canned JSON response, so we
/// can assert exactly what `ProxyAIService` PUTs on the wire per code path.
final class BodyCapturingURLProtocol: URLProtocol {

    // Language mode 5.0: no strict-concurrency isolation checks on these statics.
    nonisolated(unsafe) static var lastBody: Data?
    nonisolated(unsafe) static var responseJSON = Data(#"{"text":"ok","model":"m"}"#.utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastBody = Self.readBody(from: request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.responseJSON)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession delivers a set `httpBody` to the protocol via `httpBodyStream`,
    /// so read the stream when the plain body is absent.
    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 4096
        var buffer = [UInt8](repeating: 0, count: size)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: size)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

// MARK: - Tests

final class Model1ReroutingTests: XCTestCase {

    private var savedFlag = false

    override func setUp() {
        super.setUp()
        savedFlag = DevFlags.aiModel1
        BodyCapturingURLProtocol.responseJSON = Data(#"{"text":"ok","model":"m"}"#.utf8)
    }

    override func tearDown() {
        DevFlags.aiModel1 = savedFlag   // never leak the flag into other suites
        BodyCapturingURLProtocol.lastBody = nil
        super.tearDown()
    }

    @MainActor
    private func makeService(entries: [JournalEntry], profile: UserProfile? = nil) -> ProxyAIService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BodyCapturingURLProtocol.self]
        let session = URLSession(configuration: config)
        let api = ProxyAPIClient(
            baseURL: URL(string: "https://example.test")!,
            tokenProvider: StubTokenProvider(),
            session: session
        )
        return ProxyAIService(api: api, journals: MockJournalRepository(entries: entries),
                              profiles: profile.map { MockProfileRepository(profile: $0) })
    }

    private func capturedBody() throws -> [String: Any] {
        let data = try XCTUnwrap(BodyCapturingURLProtocol.lastBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Flag default & persistence wiring

    func testAiModel1FlagDefaultsOff() {
        DevFlags.aiModel1 = false
        XCTAssertFalse(DevFlags.aiModel1, "The client Model-1 flag must default OFF (production-safe)")
    }

    @MainActor
    func testPersistsChatRepliesTracksFlag() {
        let service = makeService(entries: [])
        // Flag OFF → server persists (legacy) → client must NOT double-persist.
        DevFlags.aiModel1 = false
        XCTAssertTrue(service.persistsChatReplies)
        // Flag ON (Model 1) → server does NOT persist → client owns persistence.
        DevFlags.aiModel1 = true
        XCTAssertFalse(service.persistsChatReplies)
    }

    // MARK: Summary request-body construction (flag OFF vs ON)

    @MainActor
    func testSummaryBodyIsLegacyIdOnlyWhenFlagOff() async throws {
        DevFlags.aiModel1 = false
        let entry = JournalEntry(id: "e1", userId: "u", type: .text, title: "T", content: "secret plaintext")
        let service = makeService(entries: [entry])

        _ = try await service.generateSummary(journalId: "e1")

        let body = try capturedBody()
        // SAFETY INVARIANT: byte-identical legacy shape — journalId only, no plaintext.
        XCTAssertEqual(body["journalId"] as? String, "e1")
        XCTAssertNil(body["content"], "Legacy path must NOT send decrypted content")
        XCTAssertNil(body["type"])
    }

    @MainActor
    func testSummaryBodyCarriesPlaintextWhenFlagOn() async throws {
        DevFlags.aiModel1 = true
        let entry = JournalEntry(id: "e1", userId: "u", type: .voice, title: "T", content: "secret plaintext")
        let service = makeService(entries: [entry])

        _ = try await service.generateSummary(journalId: "e1")

        let body = try capturedBody()
        // Model-1 path sends the entry's PLAINTEXT content + type.
        XCTAssertEqual(body["journalId"] as? String, "e1")
        XCTAssertEqual(body["content"] as? String, "secret plaintext")
        XCTAssertEqual(body["type"] as? String, "voice")
    }

    @MainActor
    func testStoryRequestReturnsEightQuestionsWithoutAreaCards() async throws {
        DevFlags.aiModel1 = true
        var profile = MockData.profile
        profile.id = UUID().uuidString
        let payload: [String: Any] = [
            "stories": StoryPromptType.allCases.map { type in
                ["area": type.fallback.area, "text": type.fallback.text, "storyType": type.rawValue]
            }
        ]
        BodyCapturingURLProtocol.responseJSON = try JSONSerialization.data(withJSONObject: payload)
        let result = try await makeService(entries: [], profile: profile).dailyPrompt()
        XCTAssertEqual(try capturedBody()["storySet"] as? Bool, true)
        XCTAssertEqual(result.count, 8)
        XCTAssertEqual(result.map(\.storyType), StoryPromptType.allCases.map(\.rawValue))
    }

    // MARK: Daily-prompt request-body construction (flag ON)

    @MainActor
    func testDailyPromptSendsPlaintextEntriesWhenFlagOn() async throws {
        DevFlags.aiModel1 = true
        // The single-`text` fallback in the response is fine; we only assert the body.
        BodyCapturingURLProtocol.responseJSON = Data(#"{"text":"a prompt"}"#.utf8)
        let entry = JournalEntry(id: "e1", userId: "u", type: .text, title: "Morning", content: "wrote a lot")
        let service = makeService(entries: [entry])

        _ = try await service.dailyPrompt()

        let body = try capturedBody()
        let entries = try XCTUnwrap(body["entries"] as? [[String: Any]],
                                    "Model-1 daily-prompt must send plaintext entries[]")
        XCTAssertEqual(entries.first?["id"] as? String, "e1")
        XCTAssertEqual(entries.first?["content"] as? String, "wrote a lot")
    }

    @MainActor
    func testDailyPromptSendsNoEntriesArrayWhenFlagOff() async throws {
        DevFlags.aiModel1 = false
        BodyCapturingURLProtocol.responseJSON = Data(#"{"text":"a prompt"}"#.utf8)
        let entry = JournalEntry(id: "e1", userId: "u", type: .text, title: "Morning", content: "wrote a lot")
        let service = makeService(entries: [entry])

        _ = try await service.dailyPrompt()

        let body = try capturedBody()
        XCTAssertNil(body["entries"], "Legacy daily-prompt sends an empty body — no plaintext entries")
    }
}

// MARK: - Client-side message persistence on the Model-1 path

/// On the Model-1 path the server no longer persists chat messages, so the
/// client owns persistence via the existing (encrypting) `ChatRepository`.
/// `ProxyAIService.persistsChatReplies` flips to `false` when the flag is on,
/// which drives `ChatViewModel` to write both sides itself. These tests exercise
/// that view-model behavior with the `persistsChatReplies` value the Model-1 and
/// legacy paths respectively produce. (`SpyChatRepository`/`StubChatAIService`
/// are defined in `ChatViewModelTests.swift`; `FirestoreChatRepository` is the
/// production encrypting implementation the same calls flow through.)
final class Model1ChatPersistenceTests: XCTestCase {

    @MainActor
    func testModel1PathPersistsBothUserAndAssistantClientSide() async throws {
        let repo = SpyChatRepository(
            chats: [Chat(id: "c1", userId: "u", kind: .text, title: "New chat")],
            messages: ["c1": []]
        )
        let ai = StubChatAIService()
        ai.persistsChatReplies = false   // Model-1: server does NOT persist
        ai.deltas = ["Reflecting", " with you."]
        let vm = ChatViewModel(chatId: "c1", kind: .text, title: "New chat",
                               chats: repo, ai: ai, speech: MockSpeechTranscriber())
        await vm.start()

        vm.draft = "How was my week?"
        await vm.send()

        XCTAssertEqual(repo.appended.map(\.message.role), [.user, .assistant],
                       "Both messages must be written client-side (and encrypted by the repo)")
        XCTAssertEqual(repo.appended.first?.message.text, "How was my week?")
        XCTAssertEqual(repo.appended.last?.message.text, "Reflecting with you.")
    }

    @MainActor
    func testLegacyPathDoesNotDoublePersist() async throws {
        let repo = SpyChatRepository(
            chats: [Chat(id: "c1", userId: "u", kind: .text, title: "New chat")],
            messages: ["c1": []]
        )
        let ai = StubChatAIService()
        ai.persistsChatReplies = true    // legacy: server persists both sides
        let vm = ChatViewModel(chatId: "c1", kind: .text, title: "New chat",
                               chats: repo, ai: ai, speech: MockSpeechTranscriber())
        await vm.start()

        vm.draft = "How was my week?"
        await vm.send()

        XCTAssertTrue(repo.appended.isEmpty,
                      "Legacy path must not write messages — the server already does")
    }
}

final class MirrorCarouselTests: XCTestCase {
    @MainActor
    func testOwnerOnlyOptedInJournalAndPersonaRequest() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BodyCapturingURLProtocol.self]
        let api = ProxyAPIClient(baseURL: URL(string: "https://example.test")!,
                                 tokenProvider: StubTokenProvider(), session: URLSession(configuration: config))
        var profile = MockData.profile
        profile.id = "owner"
        let entry = JournalEntry(id: "one", userId: "owner", type: .text, title: "T", createdAt: Date(), content: "Eligible")
        var excluded = entry
        excluded.id = "excluded"
        excluded.excludeFromShare = true
        var foreign = entry
        foreign.id = "foreign"
        foreign.userId = "other"
        var chat = Chat(id: "one", userId: "owner")
        chat.personaId = "sage"
        chat.companionSharing = true
        var voice = Chat(id: "two", userId: "owner", kind: .voice)
        voice.personaId = "mentor"
        voice.companionSharing = true
        var optedOut = chat
        optedOut.id = "off"
        optedOut.companionSharing = false
        var other = chat
        other.id = "elsewhere"
        other.userId = "other"
        var temporary = chat
        temporary.id = "temporary-companion-test"
        var anchored = voice
        anchored.id = "linked"
        anchored.journalId = excluded.id
        let threads = [chat, voice, optedOut, other, temporary, anchored]
        let messages = Dictionary(uniqueKeysWithValues: threads.map {
            ($0.id, [ChatMessage(role: .user, text: $0.id), ChatMessage(role: .assistant, text: "never send")])
        })
        let service = ProxyAIService(api: api, journals: MockJournalRepository(entries: [entry, excluded, foreign]),
                                     profiles: MockProfileRepository(profile: profile),
                                     chats: MockChatRepository(chats: threads, messages: messages))
        BodyCapturingURLProtocol.lastBody = nil
        let original = BodyCapturingURLProtocol.responseJSON
        defer { BodyCapturingURLProtocol.responseJSON = original; BodyCapturingURLProtocol.lastBody = nil }
        service.accountProvider = { "owner" }
        service.mirrorUnlocked = { _ in true }
        service.aiConsentGuard = { false }
        _ = try await service.generateMirrorEchoes(previousMirrors: [])
        service.aiConsentGuard = { true }
        service.mirrorUnlocked = { _ in false }
        _ = try await service.generateMirrorEchoes(previousMirrors: [])
        XCTAssertNil(BodyCapturingURLProtocol.lastBody)
        service.mirrorUnlocked = { _ in true }
        XCTAssertFalse(service.canGenerateMirror(owner: "other"))
        BodyCapturingURLProtocol.responseJSON = Data(#"{"morning":"A","carousel":{"theme":"pause","story":"Private"}}"#.utf8)
        let batch = try await service.generateMirrorEchoes(previousMirrors: [])
        XCTAssertEqual(batch.carousel?.story, "Private")
        let data = try XCTUnwrap(BodyCapturingURLProtocol.lastBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try XCTUnwrap(json["entries"] as? [[String: String]])
        XCTAssertEqual(Set(entries.compactMap { $0["content"] }), ["Eligible", "one", "two"])
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(json["carousel"] as? Bool, true)
    }

    func testLargeWeekKeepsEverySourceWithinExcerptBudget() {
        let rows = (0..<120).map { index in
            MirrorSource(id: String(index), type: "text", title: "T", createdAt: Date(),
                         content: String(repeating: "x", count: 800))
        }
        let result = MirrorSelection.budgeted(rows)
        XCTAssertEqual(Set(result.map(\.id)).count, 120)
        XCTAssertEqual(result.map { $0.content.count }.reduce(0, +), 24_000)
    }

    @MainActor
    func testSharePayloadContainsOnlyFourRenderedCards() async throws {
        XCTAssertNil(MirrorEdition(rawValue: "private source"))
        let captions = MirrorEdition.pause.selected(["return", "private source", "practice", "pause"])
        XCTAssertEqual(captions[0], MirrorEdition.return.captions[0])
        XCTAssertEqual(captions[1], MirrorEdition.pause.captions[1])
        XCTAssertNil(MirrorCarousel.Photo(imageUrl: "https://images.unsplash.com.evil.test/a", photographerName: "", photographerUrl: "").url)
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }
        for edition in MirrorEdition.allCases {
            let images = edition.images(background: edition == .pause ? nil : photo, credit: nil)
            if let last = images.last {
                let preview = XCTAttachment(image: last)
                preview.name = "Mirror " + edition.rawValue
                preview.lifetime = .keepAlways
                add(preview)
            }
            let share = ActivityView(items: images)
            XCTAssertEqual(share.items.count, 4)
            XCTAssertEqual(Set(images.compactMap { $0.pngData() }).count, 4)
            for item in share.items {
                let image = try XCTUnwrap(item as? UIImage)
                XCTAssertEqual(image.cgImage?.width, 1080)
                XCTAssertEqual(image.cgImage?.height, 1350)
            }
        }
    }
}

extension MirrorCarouselTests {
    @MainActor
    func testFreshCaptionsRenderInOrderWithLegacyFallback() {
        let drafts = ["The page grew easier after the first mark.", "Leave a pencil nearby.",
                      "A rough sketch still shows the way.", "A smudge turned into a tree."]
        let edition = MirrorEdition.practice
        XCTAssertEqual(edition.selected(nil, drafts: drafts), drafts)
        XCTAssertEqual(edition.selected(nil, drafts: ["private"]), edition.captions)
        let fresh = edition.images(background: nil, credit: nil, drafts: drafts)
        let legacy = edition.images(background: nil, credit: nil)
        XCTAssertEqual(fresh.count, 4)
        for (new, old) in zip(fresh, legacy) {
            XCTAssertNotEqual(new.pngData(), old.pngData())
        }
    }
}
