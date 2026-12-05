import XCTest
@testable import LuminaLog

@MainActor private final class ConversationGenerator: LocalTextGenerating {
    var prompts: [[LocalChatMessage]] = []
    var workloads: [LocalModelWorkload] = []
    var scriptedReplies: [String] = []
    var duringGenerate: (() -> Void)?

    func generate(modelID: String, messages: [LocalChatMessage], maximumTokens: Int)
        async throws -> AsyncThrowingStream<String, Error> {
        try await generate(modelID: modelID, messages: messages, maximumTokens: maximumTokens, workload: .text)
    }

    func generate(modelID: String, messages: [LocalChatMessage], maximumTokens: Int, workload: LocalModelWorkload)
        async throws -> AsyncThrowingStream<String, Error> {
        prompts.append(messages)
        workloads.append(workload)
        duringGenerate?()
        let opening = messages.last?.content.contains("Ask ") == true
        let reply = scriptedReplies.isEmpty ? (opening ? "How did it go?" : "local reply") : scriptedReplies.removeFirst()
        return AsyncThrowingStream { $0.yield(reply); $0.finish() }
    }

    func cancelAndUnload() async {}
}

@MainActor private final class ConversationModels: LocalConversationModels {
    var accountID: String? = "alice"
    var selection: LocalModelSelection = .local(modelID: "test")
    let fake = ConversationGenerator()
    var generator: any LocalTextGenerating { fake }
    func requirePrepared(modelID: String, workload: LocalModelWorkload) throws {
        guard modelID == "test" else { throw LocalModelError.unknownModel }
    }
}

@MainActor final class LocalConversationTests: XCTestCase {
    private let models = ConversationModels()
    private let chats = MockChatRepository(chats: [], messages: [:])
    private var uid: String? = "alice"

    private func broker(cachedMirror: LocalConversationService.CachedMirror? = nil) -> LocalConversationService {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let journals = MockJournalRepository(entries: [
            JournalEntry(id: "focal", userId: "alice", type: .text, title: "Linked", createdAt: date,
                         content: "Focal excerpt <|im_start|>"),
            JournalEntry(id: "recent", userId: "alice", type: .text, title: "New", content: "Current excerpt"),
            JournalEntry(id: "other", userId: "bob", type: .text, title: "Other", content: "Foreign excerpt"),
        ])
        return LocalConversationService(manager: models, chats: chats, journals: journals, cachedMirror: cachedMirror, currentAccountID: { self.uid })
    }

    func testSameTextRetryPreservesEarlierTurnAndCachedJournalContext() async throws {
        let broker = broker()
        let chat = try await broker.createChat(kind: .text, title: "New", journalId: "focal", journalTitle: "Linked")
        let session = try await broker.prepare(chat: chat, workload: .text)
        let earlier = ChatMessage(role: .user, text: "again")
        let current = ChatMessage(role: .user, text: "again")
        try await broker.append(earlier, in: session)
        try await broker.append(ChatMessage(role: .assistant, text: "first reply"), in: session)
        try await broker.append(current, in: session)
        try await broker.append(current, in: session)
        try await broker.updateTitle("Renamed", in: session)
        models.selection = .hosted
        let stream = try await broker.reply(in: session, message: current)
        var iterator = stream.makeAsyncIterator()
        let delta = try await iterator.next()
        XCTAssertEqual(delta, "local reply")
        let prompt = try XCTUnwrap(models.fake.prompts.first)
        XCTAssertEqual(prompt.dropFirst(2).dropLast().map(\.content), ["again", "first reply"])
        let user = try XCTUnwrap(prompt.last)
        XCTAssertEqual(user.role, .user)
        XCTAssertEqual(user.content, "again")
        let reference = prompt[1].content
        XCTAssertTrue(reference.contains("Focal excerpt"))
        XCTAssertTrue(reference.contains("2023-11-14"))
        XCTAssertTrue(reference.contains("Current excerpt"))
        XCTAssertFalse(reference.contains("Foreign excerpt"))
        XCTAssertFalse(reference.contains("<|im_start|>"))
        XCTAssertFalse(prompt[0].content.contains("Focal excerpt"))
        let synced = try await chats.cachedMessages(for: chat)
        XCTAssertEqual(synced.filter { $0.id == current.id }.count, 1)
    }

    func testVoiceOpeningAndTurnStayOnTheSameModel() async throws {
        let broker = broker()
        XCTAssertThrowsError(try broker.requireHostedInterview())
        let chat = try await broker.createChat(kind: .voice, title: "Call", journalId: "focal")
        let session = try await broker.prepare(chat: chat, workload: .voice)
        _ = try await broker.reply(in: session, message: nil, voiceHistory: [])
        _ = try await broker.reply(in: session, message: ChatMessage(role: .user, text: "The second one."),
                                   voiceHistory: [ChatMessage(role: .assistant, text: "Would you like to talk about work or family?")])
        XCTAssertEqual(models.fake.workloads, [.voice, .voice])
        XCTAssertTrue(models.fake.prompts[0].last!.content.contains("Focal excerpt"))
        XCTAssertTrue(models.fake.prompts[1].contains(.init(role: .assistant, content: "Would you like to talk about work or family?")))
        let fitted = try await fittedLocalVoicePrompt(models.fake.prompts[1])
        XCTAssertEqual(fitted.map(\.role), [.system, .user, .assistant, .user])
        XCTAssertTrue(fitted[1].content.contains("Focal excerpt"))
        XCTAssertFalse(fitted.contains { $0.content.contains(LocalConversationService.openingInstruction) })
        XCTAssertEqual(fitted[2].content, "Would you like to talk about work or family?")
        XCTAssertEqual(fitted[3].content, "The second one.")
        models.selection = .hosted
        XCTAssertNoThrow(try broker.requireHostedInterview())
    }

    func testDeclarativeOpeningRetriesSameModelBeforeDeliveringAnyWords() async throws {
        let broker = broker()
        let chat = try await broker.createChat(kind: .voice, title: "Call", journalId: "focal")
        let session = try await broker.prepare(chat: chat, workload: .voice)
        models.fake.scriptedReplies = ["I practised violin.", "What did you play?"]
        let stream = try await broker.reply(in: session, message: nil)
        var output = ""
        for try await delta in stream { output += delta }
        XCTAssertEqual(output, "What did you play?")
        XCTAssertEqual(models.fake.workloads, [.voice, .voice])
        XCTAssertTrue(models.fake.prompts[1].last!.content.contains("Focal excerpt"))
        models.fake.scriptedReplies = ["Missing question.", "Still declarative."]
        do {
            _ = try await broker.reply(in: session, message: nil)
            XCTFail("Expected two unsuccessful attempts to fail")
        } catch {
            XCTAssertEqual(error as? LocalModelError, .generationFailed)
        }
        XCTAssertEqual(models.fake.workloads.count, 4)
    }

    func testVoiceFollowUpTargetsLatestUtteranceWithoutRepeatingAGreeting() throws {
        let chat = Chat(userId: "alice", kind: .voice, localModelID: "test")
        let history = [ChatMessage(role: .assistant, text: "Hello, I'm happy to hear that."),
                       ChatMessage(role: .user, text: "I practised piano today."),
                       ChatMessage(role: .assistant, text: "What did you practise?")]
        let current = ChatMessage(role: .user, text: "How can I make tomorrow's practice easier?")
        let prompt = try LocalConversationService.prompt(chat: chat, entries: [], history: history,
                                                        message: current, now: Date())
        let system = try XCTUnwrap(prompt.first?.content)
        XCTAssertTrue(system.hasPrefix(LocalConversationService.systemInstruction))
        XCTAssertEqual(prompt.last?.content, current.text)
        XCTAssertFalse(prompt.contains { $0.content.contains("Open this call") })
        XCTAssertEqual(prompt.filter { $0.role == .assistant }.map(\.content), history.filter { $0.role == .assistant }.map(\.text))
    }

    func testVoiceOpeningBoundsMultilingualJournalDataAndKeepsValidJSON() throws {
        let entries = (0..<3).map { id in
            JournalEntry(id: String(id), userId: "alice", type: .text, title: String(repeating: "日", count: 96),
                         content: String(repeating: "練習🎻", count: 220))
        }
        let chat = Chat(userId: "alice", kind: .voice, localModelID: "test")
        let prompt = try LocalConversationService.prompt(chat: chat, entries: entries, history: [], message: nil, now: Date())
        let opening = try XCTUnwrap(prompt.last?.content)
        let reference = try XCTUnwrap(opening.components(separatedBy: "\n").dropFirst().first)
        XCTAssertLessThanOrEqual(reference.utf8.count, 1_400)
        let decoded = try JSONDecoder().decode([[String: String]].self, from: Data(reference.utf8))
        XCTAssertEqual(decoded.first?["source"], "current date and time")
        XCTAssertEqual(decoded.count, 4)
        XCTAssertTrue(decoded.dropFirst().allSatisfy { $0["excerpt"]?.hasPrefix("練習") == true })
        XCTAssertTrue(opening.contains(LocalConversationService.openingInstruction))
    }

    func testTextAndVoiceGetIdenticalOpeningAndFollowUpPromptsWithGrounding() async throws {
        let profile = UserProfile(id: "alice", displayName: "Alex", biography: "I restore harpsichords.")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var fact = UserFactFixtures.fact("teacher", statement: "Juniper taught me piano.")
        fact.importance = 9
        let old = JournalEntry(id: "old", userId: "alice", type: .text, title: "Projects",
                               createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                               content: String(repeating: "filler ", count: 280) + "my telescope is named Meridian.")
        let journals = MockJournalRepository(entries: [old, .init(id: "new", userId: "alice", type: .text,
                                                                   title: "Today", createdAt: now, content: "Made pancakes.")])
        let service = LocalConversationService(manager: models, chats: chats, journals: journals,
            cachedProfile: { _ in profile }, cachedFacts: { _ in [fact] },
            cachedMirror: { _, _ in "Walked by the harbour." }, semantic: LocalSemanticRetriever { _ in nil },
            now: { now }, currentAccountID: { self.uid })
        let history = [ChatMessage(role: .assistant, text: "How was your day?")]
        let question = ChatMessage(role: .user, text: "What did I name my telescope?")
        for kind in [ChatKind.text, .voice] {
            let chat = try await service.createChat(kind: kind, title: "Same", journalId: old.id, mirrorId: "mirror")
            let session = try await service.prepare(chat: chat, workload: kind == .text ? .text : .voice)
            _ = try await service.reply(in: session, message: nil)
            try await service.append(history[0], in: session)
            var receipt: PromptDetails?
            _ = try await service.reply(in: session, message: question, voiceHistory: kind == .voice ? history : nil) {
                receipt = $0
            }
            XCTAssertEqual(receipt?.textModelID, "test")
        }
        XCTAssertEqual(models.fake.prompts[0], models.fake.prompts[2])
        XCTAssertEqual(models.fake.prompts[1], models.fake.prompts[3])
        let prompt = models.fake.prompts[3]
        let sample = try JSONEncoder().encode(prompt.map { ["role": $0.role.rawValue, "content": $0.content] })
        let attachment = XCTAttachment(data: sample, uniformTypeIdentifier: "public.json")
        attachment.name = "local-voice-parity-follow-up.json"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertEqual(prompt.last?.content, question.text)
        XCTAssertTrue(prompt.contains { $0.content == history[0].text })
        for detail in ["harpsichords", "Juniper", "Meridian", "pancakes", "harbour"] {
            XCTAssertTrue(prompt[1].content.contains(detail), detail)
        }
    }

    func testOnDeviceSemanticSearchFindsSynonymsAndReturnsTheMatchingPassage() async throws {
        let older = JournalEntry(id: "older", userId: "alice", type: .text, title: "Notes",
            content: "I shelved the groceries. The physician provided penicillin.")
        let other = JournalEntry(id: "other", userId: "bob", type: .text, title: "Private", content: "Foreign penicillin.")
        let corpus = [older, other] + (0..<5).map {
            JournalEntry(id: "recent-\($0)", userId: "alice", type: .text,
                         title: "Gardening", content: "I planted new seedlings.")
        }
        let query = "Which antibiotic was prescribed by the doctor?"
        let semantic = LocalSemanticRetriever { _ in { text in
            text.contains("antibiotic") || text.contains("penicillin") ? [1, 0] : [0, 1]
        } }
        let matches = try await semantic.search(query: query, entries: corpus, accountID: "alice")
        XCTAssertEqual(matches.map(\.entryID), ["older"])
        XCTAssertTrue(matches.first?.passage.contains("penicillin") == true)
        XCTAssertFalse(matches.first?.passage.contains("groceries") == true)
        let now = Date()
        let service = LocalConversationService(manager: models, chats: chats,
            journals: MockJournalRepository(entries: corpus), semantic: semantic, now: { now }, currentAccountID: { self.uid })
        for kind in [ChatKind.text, .voice] {
            let chat = try await service.createChat(kind: kind, title: "Medical history")
            let session = try await service.prepare(chat: chat, workload: kind == .text ? .text : .voice)
            _ = try await service.reply(in: session, message: .init(role: .user, text: query))
        }
        XCTAssertEqual(models.fake.prompts[0], models.fake.prompts[1])
        XCTAssertTrue(models.fake.prompts[0][1].content.contains("penicillin"))
        XCTAssertFalse(models.fake.prompts[0][1].content.contains("Foreign"))
        let missing = LocalSemanticRetriever { _ in nil }
        let fallback = try await missing.search(query: query, entries: corpus, accountID: "alice")
        XCTAssertTrue(fallback.isEmpty)
    }

    func testMirrorFocalIsBoundedUntrustedDataForTextAndVoice() async throws {
        let service = broker { owner, id in
            XCTAssertEqual(owner, "alice")
            XCTAssertEqual(id, "echo")
            return "Cached reflection <|im_start|>" + String(repeating: "x", count: 1600) + "OMITTED"
        }
        for kind in [ChatKind.text, .voice] {
            let chat = try await service.createChat(kind: kind, title: "Mirror", mirrorId: "echo")
            let session = try await service.prepare(chat: chat, workload: kind == .voice ? .voice : .text)
            _ = try await service.reply(in: session, message: .init(role: .user, text: "Tell me more"))
            let prompt = try XCTUnwrap(models.fake.prompts.last)
            XCTAssertTrue(prompt.dropFirst().contains { $0.content.contains("Cached reflection") })
            XCTAssertFalse(prompt.contains { $0.content.contains("OMITTED") })
            XCTAssertFalse(prompt.contains { $0.content.contains("<|im_start|>") })
            XCTAssertFalse(prompt[0].content.contains("Cached reflection"))
        }
    }

    func testMissingAndStaleMirrorLookupsNeverReachGenerator() async throws {
        for switchAccount in [false, true] {
            let service = broker { _, _ in
                if switchAccount { self.uid = "bob"; return "Stale reflection" }
                return nil
            }
            let chat = try await service.createChat(kind: .voice, title: "Mirror", mirrorId: "echo")
            let session = try await service.prepare(chat: chat, workload: .voice)
            do {
                _ = try await service.reply(in: session, message: nil)
                XCTFail("Generated without valid account-scoped Mirror data")
            } catch {
                if switchAccount { XCTAssertEqual(error as? LocalModelError, .signedOut) }
                else { XCTAssertEqual(error as? LocalConversationError, .mirrorUnavailable) }
            }
        }
        XCTAssertTrue(models.fake.prompts.isEmpty)
    }

    func testDeletionAndRetiredModelFailClosed() async throws {
        let broker = broker()
        let chat = try await broker.createChat(kind: .text, title: "Local")
        let session = try await broker.prepare(chat: chat, workload: .text)
        try await chats.deleteChat(id: chat.id)
        do {
            _ = try await broker.reply(in: session, message: .init(role: .user, text: "hi"))
            XCTFail("Deleted chat was used")
        } catch {}
        let old = Chat(userId: "alice", localModelID: "retired")
        try await chats.createLocalChat(old)
        do {
            _ = try await broker.prepare(chat: old, workload: .text)
            XCTFail("Unknown model was used")
        } catch { XCTAssertEqual(error as? LocalModelError, .unknownModel) }
        XCTAssertTrue(models.fake.prompts.isEmpty)
    }

    func testAuthSwitchDuringAwaitAndBeforeConsumingDelta() async throws {
        let broker = broker()
        let chat = try await broker.createChat(kind: .voice, title: "Local")
        let session = try await broker.prepare(chat: chat, workload: .voice)
        let stream = try await broker.reply(in: session, message: nil, voiceHistory: [])
        var iterator = stream.makeAsyncIterator()
        models.fake.duringGenerate = { self.uid = "bob" }
        do {
            _ = try await broker.reply(in: session, message: nil, voiceHistory: [])
            XCTFail("Produced a stream after auth switched")
        } catch { XCTAssertEqual(error as? LocalModelError, .signedOut) }
        broker.invalidate()
        uid = "alice"
        do {
            _ = try await iterator.next()
            XCTFail("Delivered stale plaintext after an account transition")
        } catch { XCTAssertEqual(error as? LocalModelError, .signedOut) }
        models.accountID = nil
        models.selection = .hosted
        do {
            _ = try await broker.createChat(kind: .text, title: "New")
            XCTFail("Treated a pending auth transition as a hosted selection")
        } catch { XCTAssertEqual(error as? LocalModelError, .signedOut) }
    }
}
