import Foundation
import XCTest
@testable import LuminaLog

/// Scripted tokens drive the production text and voice controllers (no MLX or microphone).
@MainActor
final class IntegrationConversationModels: LocalConversationModels, LocalTextGenerating {
    var accountID: String?
    var selection = LocalModelSelection.local(modelID: "fixture")
    var prepared = true
    var generator: any LocalTextGenerating { self }
    var prompts: [[LocalChatMessage]] = []
    var modelIDs: [String] = []
    var failNext = false
    var holdNext = false
    var holdNextBeforeFirstToken = false
    var scriptedReplies: [String] = []
    var heldStream: AsyncThrowingStream<String, Error>.Continuation?
    static let greeting = "What would you like to discuss?"

    init(uid: String) { accountID = uid }

    func requirePrepared(modelID: String, workload: LocalModelWorkload) throws {
        guard ["fixture", "second-fixture"].contains(modelID), prepared else { throw LocalModelError.notInstalled }
    }

    func generate(modelID: String, messages: [LocalChatMessage], maximumTokens: Int)
        async throws -> AsyncThrowingStream<String, Error> {
        prompts.append(messages)
        modelIDs.append(modelID)
        if failNext { failNext = false; throw LocalModelError.generationFailed }
        if holdNextBeforeFirstToken {
            holdNextBeforeFirstToken = false
            let (stream, feed) = AsyncThrowingStream<String, Error>.makeStream()
            heldStream = feed
            return stream
        }
        if holdNext {
            holdNext = false
            let (stream, feed) = AsyncThrowingStream<String, Error>.makeStream()
            heldStream = feed
            feed.yield(Self.greeting + " ")
            return stream
        }
        let opening = messages.last?.content.contains("Ask ") == true
        let reply = scriptedReplies.isEmpty ? (opening ? Self.greeting : "Synthetic reply.") : scriptedReplies.removeFirst()
        return AsyncThrowingStream { $0.yield(reply); $0.finish() }
    }

    func cancelAndUnload() async { heldStream?.finish(throwing: CancellationError()) }
}

private struct SyntheticSpeech: LocalVoiceEngineProviding, VoiceFrameClassifying, VoiceSpeechToText, VoiceTextToSpeech {
    var modelIdentifier: String? = nil
    func prepare(status: @escaping @Sendable (String) -> Void) async throws -> LocalVoiceEngineSet {
        .init(classifier: self, speechToText: self, neuralVoice: nil, systemVoice: self)
    }
    func prepareVoice(_ choice: CallVoiceChoice) async throws {}
    func unload() async {}
    func reset() async {}
    func probability(for frame: [Float]) async throws -> Float { frame.first ?? 0 }
    func transcribe(_ samples: [Float]) async throws -> String { "The piano lesson." }
    func synthesize(_ text: String) async throws -> [Float] { Array(repeating: 0.1, count: 2400) }
}

final class SyntheticCallAudio: VoiceCallAudio, @unchecked Sendable {
    var onInterruption: (@Sendable () -> Void)?
    var onUserAudio: (@Sendable ([Float]) -> Void)?
    var onAssistantAudio: (@Sendable ([Float]) -> Void)?
    var onAudioLevels: (@Sendable (VoiceAudioLevels) -> Void)?
    var didPlay: (@Sendable () -> Void)?
    let (input, feed) = AsyncStream<[Float]>.makeStream()
    var muted = false
    var stopped = false

    func microphone() -> AsyncStream<[Float]> { input }
    func start() throws {}
    func stop() { stopped = true; feed.finish() }
    func setMuted(_ muted: Bool) { self.muted = muted }
    func play(_ samples: [Float]) async {
        onAssistantAudio?(samples)
        didPlay?()
    }
    func stopPlayback() {}

    func utterance(voicedFrames: Int = 4) {
        let samples = [Float](repeating: 1, count: voicedFrames * VoiceCapturePipeline.frameSize)
            + [Float](repeating: 0, count: 3 * VoiceCapturePipeline.frameSize)
        onUserAudio?(samples)
        feed.yield(samples)
    }
}

@MainActor
private final class DelayedRecordingUpload: MediaUploader {
    var resume: CheckedContinuation<Void, Never>?
    var cached = false

    func uploadRecording(fileURL: URL, chatId: String, reserveKey: @escaping (String) async throws -> Void) async throws -> MediaItem {
        await withCheckedContinuation { resume = $0 }
        return MediaItem(s3Key: "synthetic-recording", kind: .audio)
    }

    func cacheLocalOriginal(_ fileURL: URL, for s3Key: String) async { cached = true }
    func upload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> MediaItem { throw URLError(.unsupportedURL) }
    func prepareUpload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> PreparedUpload { throw URLError(.unsupportedURL) }
    func presignUpload(s3Key: String?, kind: MediaKind, ext: String, bytes: Int, journalId: String) async throws -> (s3Key: String, url: URL) {
        throw URLError(.unsupportedURL)
    }
    func viewURL(for s3Key: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func localFileURL(for s3Key: String) async throws -> URL { throw URLError(.unsupportedURL) }
}

private final class NoHostedToken: TokenProvider {
    func idToken(forceRefresh: Bool) async throws -> String {
        XCTFail("A local call attempted a hosted request")
        throw URLError(.cancelled)
    }
}

@MainActor
func syntheticVoiceService(chats: ChatRepository, ai: AIService, audio: SyntheticCallAudio,
                           media: MediaUploader? = nil, speechModelIdentifier: String? = nil) -> LocalVoiceCallService {
    LocalVoiceCallService(
        api: ProxyAPIClient(baseURL: URL(string: "https://example.invalid")!, tokenProvider: NoHostedToken()),
        ai: ai, media: media, chats: chats, engineProvider: SyntheticSpeech(modelIdentifier: speechModelIdentifier),
        makeAudio: { audio }, requestMicPermission: { true }
    )
}

@MainActor
final class LocalConversationIntegrationTests: XCTestCase {
    private let uid = MockData.userId
    private lazy var models = IntegrationConversationModels(uid: uid)
    private let chats = MockChatRepository(chats: [], messages: [:])
    private let ai = StubChatAIService()
    private let audio = SyntheticCallAudio()
    private lazy var broker = LocalConversationService(
        manager: models, chats: chats,
        journals: MockJournalRepository(entries: [.init(id: "focal", userId: uid, type: .text,
                                                        title: "Practice", content: "Practiced piano on Tuesday.")]),
        currentAccountID: { [weak self] in self?.models.accountID }
    )
    private lazy var service = syntheticVoiceService(chats: chats, ai: ai, audio: audio, media: MockMediaUploader())

    private func textViewModel(_ chat: Chat) async -> ChatViewModel {
        let vm = ChatViewModel(chatId: chat.id, kind: .text, title: chat.title, chats: chats, ai: ai, speech: MockSpeechTranscriber())
        await vm.start(localConversations: broker)
        return vm
    }

    func testChangingDefaultUsesNewModelForNextTextChatAndVoiceCall() async throws {
        let original = try await broker.createChat(kind: .text, title: "Earlier")
        models.selection = .local(modelID: "second-fixture")

        let next = try await broker.createChat(kind: .text, title: "New")
        let text = await textViewModel(next)
        text.draft = "What did I practice?"
        await text.send()
        XCTAssertNil(text.failedSend)
        XCTAssertEqual(models.modelIDs, ["second-fixture"])

        let call = VoiceCallViewModel(voice: service, chats: chats, credits: MockCreditService())
        await call.start(localConversations: broker)
        try await waitUntil { call.transcript.first?.role == .assistant }
        XCTAssertEqual(call.chat?.localModelID, "second-fixture")
        XCTAssertEqual(call.transcript.first?.modelUsage?.textModelID, "second-fixture")
        await call.endCall()

        let earlier = await textViewModel(original)
        earlier.draft = "Continue our conversation."
        await earlier.send()
        XCTAssertEqual(models.modelIDs, ["second-fixture", "second-fixture", "fixture"])
        XCTAssertEqual(ai.streamCalls + ai.voiceContextCalls + ai.voiceTurnContextCalls, 0)
    }

    func testMissingAssetsFailureAndRetryKeepOriginalUserIDAndPinnedRoute() async throws {
        let chat = try await broker.createChat(kind: .text, title: "New", journalId: "focal")
        let vm = await textViewModel(chat)
        models.selection = .hosted
        models.prepared = false
        vm.draft = "What did I practice?"
        await vm.send()
        let original = try XCTUnwrap(vm.failedSend)
        XCTAssertFalse(original.isPersisted)
        XCTAssertEqual(original.explanation, LocalModelError.notInstalled.localizedDescription)
        models.prepared = true
        models.failNext = true
        await vm.retry()
        XCTAssertEqual(vm.failedSend?.isPersisted, true)
        await vm.retry()
        XCTAssertNil(vm.failedSend)
        let saved = try await chats.cachedMessages(for: chat)
        XCTAssertEqual(saved.map(\.role), [.user, .assistant])
        XCTAssertEqual(saved.first?.id, original.message.id)
        XCTAssertEqual(saved.last?.id, original.message.id + "-reply")
        XCTAssertTrue(models.prompts.last?.contains { $0.content.contains("Practiced piano") } == true)
        XCTAssertEqual(models.modelIDs, ["fixture", "fixture"])
        XCTAssertEqual(ai.streamCalls, 0)
    }

    func testCancellationDropsPartialReplyAndAllowsStableRetry() async throws {
        let chat = try await broker.createChat(kind: .text, title: "New")
        let vm = await textViewModel(chat)
        models.holdNext = true
        vm.draft = "First question"
        let send = Task { await vm.send() }
        try await waitUntil { vm.streamingReply != nil }
        vm.cancelLocalReply()
        await send.value
        XCTAssertEqual(vm.failedSend?.isPersisted, true)
        XCTAssertNil(vm.streamingReply)
        let saved = try await chats.cachedMessages(for: chat)
        XCTAssertEqual(saved.map(\.role), [.user])
        await vm.retry()
        let retried = try await chats.cachedMessages(for: chat)
        XCTAssertEqual(retried.map(\.role), [.user, .assistant])
        XCTAssertEqual(ai.streamCalls, 0)
    }

    func testLocalDictationFailsClosedWhenTranscriberOnlySupportsDefaultRecognition() async throws {
        let speech = MockSpeechTranscriber()
        let chat = try await broker.createChat(kind: .text, title: "New")
        let vm = ChatViewModel(chatId: chat.id, kind: .text, title: chat.title, chats: chats, ai: ai, speech: speech)
        await vm.start(localConversations: broker)
        await vm.startDictation()
        try await waitUntil { vm.showDictationDeniedAlert }
        XCTAssertEqual(vm.dictationErrorMessage, SpeechTranscriberError.onDeviceUnavailable.localizedDescription)
        XCTAssertEqual(speech.startLiveCalls, 0)
        XCTAssertTrue(vm.draft.isEmpty)
    }

    func testMissingDurableMetadataPreventsSending() async {
        let vm = await textViewModel(Chat(id: "absent", userId: uid))
        vm.draft = "Hello"
        XCTAssertFalse(vm.canSend)
        await vm.send()
        XCTAssertNotNil(vm.metadataError)
        XCTAssertEqual(ai.streamCalls, 0)
        XCTAssertTrue(models.prompts.isEmpty)
    }

    func testLocalGenerationFailureEndsVoiceWithoutHostedFallback() async throws {
        models.failNext = true
        let vm = VoiceCallViewModel(voice: service, chats: chats, credits: MockCreditService())
        await vm.start(localConversations: broker)
        try await waitUntil { vm.phase == .ended(reason: LocalModelError.generationFailed.localizedDescription) }
        XCTAssertTrue(vm.transcript.isEmpty)
        XCTAssertEqual(ai.voiceContextCalls, 0)
        XCTAssertEqual(ai.voiceTurnContextCalls, 0)
        XCTAssertTrue(audio.stopped)
    }

    func testLaterVoiceFailureKeepsPlayedSentenceAndExcludesNotice() async throws {
        let vm = VoiceCallViewModel(voice: service, chats: chats, credits: MockCreditService())
        await vm.start(localConversations: broker)
        try await waitUntil { vm.transcript.count == 1 && vm.speakingState == .listening }
        let chat = try XCTUnwrap(vm.chat)
        let played = expectation(description: "Follow-up sentence reached audio output")
        let noticePlayed = expectation(description: "Failure notice reached audio output")
        audio.didPlay = { played.fulfill() }
        models.holdNext = true
        audio.utterance()
        await fulfillment(of: [played], timeout: 3)
        audio.didPlay = { noticePlayed.fulfill() }
        let feed = try XCTUnwrap(models.heldStream)
        feed.yield("Unspoken trailing fragment")
        feed.finish(throwing: LocalModelError.generationFailed)
        await fulfillment(of: [noticePlayed], timeout: 3)
        try await waitUntil { vm.phase == .ended(reason: LocalModelError.generationFailed.localizedDescription) }
        await LocalVoiceCallService.waitForRecordingSave(chatId: chat.id)

        let expected = [IntegrationConversationModels.greeting, "The piano lesson.", IntegrationConversationModels.greeting]
        XCTAssertEqual(vm.transcript.map(\.text), expected)
        XCTAssertEqual(vm.transcript.compactMap(\.voiceSequence), [0, 1, 2])
        let saved = try await chats.cachedMessages(for: chat)
        XCTAssertEqual(saved.map(\.text), expected)
        XCTAssertEqual(saved.map(\.id), vm.transcript.map(\.id))
        XCTAssertEqual(ai.streamCalls + ai.voiceContextCalls + ai.voiceTurnContextCalls, 0)
    }

    func testExistingHostedChatKeepsHostedRouteWithLocalDefault() async throws {
        let chat = try await chats.createChat(kind: .text, title: "Hosted")
        let vm = await textViewModel(chat)
        vm.draft = "A hosted turn"
        await vm.send()
        XCTAssertEqual(ai.streamCalls, 1)
        XCTAssertTrue(models.prompts.isEmpty)
    }

    func testHostedVoiceUsesHostedContextAndDecodesInterviewProgress() async throws {
        let chat = try await chats.createChat(kind: .voice, title: "Hosted call")
        let conversation = try await VoiceCallConversation(chat: chat, broker: broker)
        var hostedInitial = 0
        let context = try await conversation.hostedContext {
            hostedInitial += 1
            return VoiceCallContext(name: "", bio: "", profile: [:], todayContext: "",
                                    ragContext: "hosted retrieval", focalEntry: nil)
        }
        var chunks: [VoiceReplyChunk] = []
        try await conversation.consume(message: nil, history: [], hosted: {
            AsyncThrowingStream {
                $0.yield(#"{"promptDetails":{"systemPrompt":"Synthetic interviewer","messages":[{"role":"user","content":"Hello"}],"context":[]}}"#)
                $0.yield(#"{"delta":"Hosted question","interview":{"item":"A2","sectionComplete":false}}"#)
                $0.finish()
            }
        }, receive: { chunks.append($0) })
        XCTAssertEqual(hostedInitial, 1)
        XCTAssertEqual(context?.ragContext, "hosted retrieval")
        XCTAssertNil(chunks.first?.delta)
        XCTAssertEqual(chunks.first?.promptDetails?.systemPrompt, "Synthetic interviewer")
        XCTAssertEqual(chunks.first?.promptDetails?.messages.first?.content, "Hello")
        XCTAssertEqual(chunks.last?.delta, "Hosted question")
        XCTAssertEqual(chunks.last?.interview?.item, "A2")
        XCTAssertTrue(models.prompts.isEmpty)
    }

    func testInterviewRefusesLocalBeforeChatCreationOrSpeechStartup() async throws {
        let section = LifeInterviewSection(key: "A", title: "Early life", minutes: 5, sensitive: false, opening: "Hello", items: [])
        let vm = VoiceCallViewModel(voice: service, chats: chats, credits: MockCreditService(),
                                    interview: .init(interviewId: "fixture", section: section))
        await vm.start(localConversations: broker)
        XCTAssertEqual(vm.phase, .failed(message: LocalConversationError.interviewUnavailable.localizedDescription))
        let (records, _) = try await chats.fetchAllChatsWithSource()
        XCTAssertTrue(records.isEmpty)
        XCTAssertTrue(models.prompts.isEmpty)
    }

    func testMicrophoneConnectsWhileHostedJournalContextIsStillLoading() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        ai.beforeVoiceContext = { for await _ in gate {} }
        defer { release.finish() }
        let vm = VoiceCallViewModel(voice: service, chats: chats, credits: MockCreditService())
        let start = Task { await vm.start() }
        try await waitUntil { self.ai.voiceContextCalls == 1 && vm.phase == .active }
        // The hosted opening must still be waiting for the exact request context.
        // NoHostedToken fails this test if a request runs before the gate opens.
        await vm.endCall()
        release.finish()
        await start.value
    }

    func testVoiceOpeningBargeInAndFollowUpUseOnlyCachedContextAndHeardHistory() async throws {
        models.holdNext = true
        let vm = VoiceCallViewModel(voice: service, chats: chats, credits: MockCreditService(), journalId: "focal")
        await vm.start(localConversations: broker)
        try await waitUntil { vm.assistantPartial == IntegrationConversationModels.greeting }
        let chat = try XCTUnwrap(vm.chat)
        vm.toggleMute()
        XCTAssertTrue(audio.muted)
        vm.toggleMute()
        models.selection = .hosted
        audio.utterance()
        try await waitUntil { vm.transcript.count == 3 && vm.speakingState == .listening }
        XCTAssertEqual(vm.transcript.map(\.text), [IntegrationConversationModels.greeting, "The piano lesson.", "Synthetic reply."])
        XCTAssertEqual(vm.transcript.compactMap(\.voiceSequence), [0, 1, 2])
        XCTAssertEqual(models.modelIDs, ["fixture", "fixture"])
        XCTAssertTrue(models.prompts.allSatisfy { prompt in prompt.contains { $0.content.contains("Practiced piano") } })
        XCTAssertEqual(models.prompts[1].last?.content, "The piano lesson.")
        XCTAssertTrue(models.prompts[1].contains(.init(role: .assistant, content: IntegrationConversationModels.greeting)))
        XCTAssertEqual(ai.voiceContextCalls, 0)
        XCTAssertEqual(ai.voiceTurnContextCalls, 0)
        await vm.endCall()
        await LocalVoiceCallService.waitForRecordingSave(chatId: chat.id)
        let saved = try await chats.cachedMessages(for: chat)
        XCTAssertEqual(saved.map(\.id), vm.transcript.map(\.id))
        let parent = try await chats.cachedChat(id: chat.id)
        XCTAssertNotNil(parent.recordingPath, "ordinary hang-up retains the recording save")
    }

    func testConfirmedUserSpeechBeforeOpeningAudioIsNotDroppedAndNextTurnStillWorks() async throws {
        // A local model may take several seconds before the first sentence. The
        // microphone must accept the user during that thinking interval.
        models.holdNextBeforeFirstToken = true
        models.scriptedReplies = ["Your piano practice lasted seventeen minutes.", "You practised at Cedar Park."]
        let vm = VoiceCallViewModel(voice: service, chats: chats, credits: MockCreditService(), journalId: "focal")
        await vm.start(localConversations: broker)
        try await waitUntil { self.models.heldStream != nil }
        let staleOpening = try XCTUnwrap(models.heldStream)
        // Short intentional speech is confirmed, without the four frames
        // required to interrupt audible assistant playback.
        audio.utterance(voicedFrames: 2)
        try await waitUntil { vm.transcript.count == 2 && vm.speakingState == .listening }
        XCTAssertEqual(vm.transcript.map(\.text), ["The piano lesson.", "Your piano practice lasted seventeen minutes."])
        guard models.prompts.count == 2 else {
            staleOpening.finish()
            await vm.endCall()
            return XCTFail("Expected the confirmed microphone turn to reach the model")
        }
        XCTAssertTrue(models.prompts[1].last?.content.contains("The piano lesson.") == true)
        XCTAssertFalse(models.prompts[1].contains { $0.role == .assistant })
        // Late output from the cancelled opening cannot enter audio/history.
        staleOpening.yield("A late opening must not be heard.")
        staleOpening.finish()
        audio.utterance()
        try await waitUntil { vm.transcript.count == 4 && vm.speakingState == .listening }
        XCTAssertEqual(vm.transcript.map(\.text), ["The piano lesson.", "Your piano practice lasted seventeen minutes.",
                                                  "The piano lesson.", "You practised at Cedar Park."])
        XCTAssertEqual(vm.transcript.compactMap(\.voiceSequence), [0, 1, 2, 3])
        XCTAssertTrue(models.prompts[2].contains(.init(role: .assistant, content: "Your piano practice lasted seventeen minutes.")))
        XCTAssertEqual(ai.streamCalls + ai.voiceContextCalls + ai.voiceTurnContextCalls, 0)
        XCTAssertFalse(audio.stopped)
        await vm.endCall()
    }

    func testLocalVoiceTurnsRecordActualSpeechEngineAndPinnedModel() async throws {
        let voice = syntheticVoiceService(chats: chats, ai: ai, audio: audio, speechModelIdentifier: "fixture-speech")
        let vm = VoiceCallViewModel(voice: voice, chats: chats, credits: MockCreditService())
        await vm.start(localConversations: broker)
        try await waitUntil { vm.transcript.count == 1 && vm.speakingState == .listening }
        audio.utterance()
        try await waitUntil { vm.transcript.count == 3 && vm.speakingState == .listening }
        XCTAssertEqual(vm.transcript[1].modelUsage?.speechToTextModelID, "fixture-speech")
        XCTAssertNil(vm.transcript[1].modelUsage?.textModelID)
        for message in vm.transcript.filter({ $0.role == .assistant }) {
            XCTAssertEqual(message.modelUsage?.textModelID, "fixture")
            XCTAssertEqual(message.modelUsage?.textToSpeechVoiceIDs, ["fixture-speech"])
            XCTAssertNil(message.modelUsage?.speechToTextModelID)
        }
        let chat = try XCTUnwrap(vm.chat)
        await vm.endCall()
        let saved = try await chats.cachedMessages(for: chat)
        XCTAssertEqual(saved.map(\.modelUsage), vm.transcript.map(\.modelUsage))
    }

    func testHostedInterviewOpeningRecordsKnownSpeechWithoutInventingATextModel() async throws {
        models.selection = .hosted
        let voice = syntheticVoiceService(chats: chats, ai: ai, audio: audio, speechModelIdentifier: "fixture-speech")
        let section = LifeInterviewSection(key: "A", title: "Early life", minutes: 5, sensitive: false,
                                           opening: "Tell me about where you grew up.", items: [])
        let vm = VoiceCallViewModel(voice: voice, chats: chats, credits: MockCreditService(),
                                    interview: .init(interviewId: "fixture-hosted", section: section))
        await vm.start(localConversations: broker)
        try await waitUntil { vm.transcript.count == 1 && vm.speakingState == .listening }
        let message = try XCTUnwrap(vm.transcript.first)
        XCTAssertEqual(message.text, "Tell me about where you grew up.")
        XCTAssertNil(message.modelUsage?.textModelID)
        XCTAssertNil(message.modelUsage?.speechToTextModelID)
        XCTAssertEqual(message.modelUsage?.textToSpeechVoiceIDs, ["fixture-speech"])
        XCTAssertNil(message.promptDetails)
        XCTAssertTrue(models.prompts.isEmpty, "The interview opening is scripted, not generated by a local text model")
        await vm.endCall()
    }

    func testSeveralUserTurnsUseFreshModelOutputsAndHeardConversationHistory() async throws {
        models.scriptedReplies = ["What would you like to reflect on?", "The first answer is about piano.",
                                  "The second answer is about your walk.", "The third answer is about tomorrow."]
        let vm = VoiceCallViewModel(voice: service, chats: chats, credits: MockCreditService())
        await vm.start(localConversations: broker)
        try await waitUntil { vm.transcript.count == 1 && vm.speakingState == .listening }
        for count in 1...3 {
            audio.utterance()
            try await waitUntil { vm.transcript.count == 1 + 2 * count && vm.speakingState == .listening }
        }
        XCTAssertEqual(models.prompts.count, 4)
        XCTAssertEqual(vm.transcript.filter { $0.role == .assistant }.map(\.text),
                       ["What would you like to reflect on?", "The first answer is about piano.",
                        "The second answer is about your walk.", "The third answer is about tomorrow."])
        XCTAssertEqual(models.prompts[3].filter { $0.role == .assistant }.map(\.content),
                       ["What would you like to reflect on?", "The first answer is about piano.", "The second answer is about your walk."])
        XCTAssertEqual(vm.transcript.compactMap(\.voiceSequence), Array(0...6))
        XCTAssertTrue(vm.transcript.filter { $0.role == .user }.allSatisfy { $0.modelUsage == nil })
        XCTAssertTrue(vm.transcript.filter { $0.role == .assistant }.allSatisfy {
            $0.modelUsage?.textModelID == "fixture" && $0.modelUsage?.textToSpeechVoiceIDs == []
        })
        XCTAssertEqual(ai.streamCalls + ai.voiceContextCalls + ai.voiceTurnContextCalls, 0)
        XCTAssertFalse(audio.stopped)
        await vm.endCall()
    }

    func testSignOutDuringRecordingSaveCannotCacheOrAttachToNextAccount() async throws {
        let media = DelayedRecordingUpload()
        let voice = syntheticVoiceService(chats: chats, ai: ai, audio: audio, media: media)
        let vm = VoiceCallViewModel(voice: voice, chats: chats, credits: MockCreditService())
        await vm.start(localConversations: broker)
        try await waitUntil { vm.transcript.count == 1 }
        let chat = try XCTUnwrap(vm.chat)
        await vm.endCall()
        try await waitUntil { media.resume != nil }
        broker.invalidate()
        models.accountID = "other"
        voice.invalidateAccount()
        media.resume?.resume()
        await LocalVoiceCallService.waitForRecordingSave(chatId: chat.id)
        let parent = try await chats.cachedChat(id: chat.id)
        XCTAssertFalse(media.cached)
        XCTAssertNil(parent.recordingPath)
    }

    func testAccountInvalidationDiscardsSyntheticRecordingAndStaleGeneration() async throws {
        models.holdNext = true
        let vm = VoiceCallViewModel(voice: service, chats: chats, credits: MockCreditService())
        await vm.start(localConversations: broker)
        try await waitUntil { vm.assistantPartial != nil }
        let chat = try XCTUnwrap(vm.chat)
        let fm = FileManager.default
        func stagedAudio() -> Bool {
            (try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path))?.contains { $0.hasPrefix("voice-call-" + chat.id) } ?? false
        }
        try await waitUntil { stagedAudio() }
        broker.invalidate()
        models.accountID = "other"
        service.invalidateAccount()
        await models.cancelAndUnload()
        models.accountID = uid
        await vm.endCall()
        try await waitUntil { !stagedAudio() }
        XCTAssertTrue(audio.stopped)
        let parent = try await chats.cachedChat(id: chat.id)
        let saved = try await chats.cachedMessages(for: chat)
        XCTAssertNil(parent.recordingPath)
        XCTAssertTrue(saved.isEmpty)
        XCTAssertEqual(ai.voiceContextCalls, 0)
    }
}
