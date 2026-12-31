import XCTest
@testable import LuminaLog

/// The model-free rules of the local voice call: when a turn starts and ends,
/// how a streamed reply is cut into sentences, and what a voice turn sends.
final class LocalVoiceTurnTests: XCTestCase {

    @MainActor
    func testOpeningAndReplyReportCreditExhaustionInsteadOfConnectionFailure() {
        let error = ProxyAPIError.httpError(statusCode: 402, body: #"{"error":"allowance_exhausted"}"#)
        XCTAssertEqual(LocalVoiceCallService.selectedModelFailure(error),
                       AllowanceRefusal(reason: .allowanceExhausted).message)
        XCTAssertNil(LocalVoiceCallService.selectedModelFailure(URLError(.timedOut)))
    }

    @MainActor
    func testRestoreCombinesOnlyThisInterviewsSittingsAcrossParts() async throws {
        let chats = MockChatRepository(chats: [], messages: [:])
        let first = try await chats.createInterviewChat(title: "A", interviewId: "mine", section: "A", item: "A1")
        let other = try await chats.createInterviewChat(title: "Other", interviewId: "other", section: "A", item: "A1")
        let second = try await chats.createInterviewChat(title: "B", interviewId: "mine", section: "B", item: "B1")
        try await chats.appendMessage(ChatMessage(role: .user, text: "unrelated"), to: other.id)
        let fixture = (0..<55).map { ChatMessage(id: String($0), role: $0 % 3 == 0 ? .assistant : .user, text: $0 % 4 == 0 ? "again" : "turn \($0)") }
        for (i, turn) in fixture.enumerated() {
            try await chats.appendMessage(turn, to: i < 30 ? first.id : second.id)
        }
        let restored = try await chats.conversationHistory(chatId: second.id, interviewId: "mine")
        XCTAssertEqual(restored, fixture)
        let new = try await chats.createInterviewChat(title: "Fresh", interviewId: "new", section: "A", item: "A1")
        let fresh = try await chats.conversationHistory(chatId: new.id, interviewId: "new")
        XCTAssertTrue(fresh.isEmpty)
    }

    func testClockCorrectionKeepsSpokenSequence() {
        let first = ChatMessage(role: .assistant, text: "first", createdAt: .distantFuture, voiceSequence: 0)
        let second = ChatMessage(role: .user, text: "next", createdAt: .distantPast, voiceSequence: 1)
        XCTAssertEqual([second, first].sorted(by: ChatMessage.transcriptOrder), [first, second])
    }

    // MARK: - VoiceTurnDetector

    private func run(_ probabilities: [Float], config: VoiceTurnDetector.Config = .default) -> [VoiceTurnDetector.Event] {
        var detector = VoiceTurnDetector(config: config)
        return probabilities.flatMap { detector.ingest(probability: $0) }
    }

    func testSilenceProducesNoEvents() {
        XCTAssertEqual(run([0.0, 0.1, 0.3, 0.5]), [])
    }

    func testSpeechThenSilenceEndsTheTurnAfterThreeSilentFrames() {
        let events = run([0.9, 0.9, 0.9, 0.1, 0.1, 0.1])
        XCTAssertEqual(events, [.started, .confirmed, .ended(voicedFrames: 3, trailingSilenceFrames: 3)])
    }

    func testAShortPauseDoesNotEndTheTurn() {
        // Two silent frames (about 510 ms) mid-thought, then the user carries on.
        let events = run([0.9, 0.9, 0.1, 0.1, 0.9, 0.1, 0.1, 0.1])
        XCTAssertEqual(events, [.started, .confirmed, .ended(voicedFrames: 3, trailingSilenceFrames: 3)])
    }

    func testSoftSpeechKeepsTheSegmentOpenButIsNotCountedAsVoiced() {
        // 0.4 is above the end threshold (hysteresis) and below the start threshold.
        let events = run([0.9, 0.4, 0.4, 0.1, 0.1, 0.1])
        XCTAssertEqual(events, [.started, .ended(voicedFrames: 1, trailingSilenceFrames: 3)])
    }

    func testABlipNeverReachesSustained() {
        // One voiced frame: a cough or "mm". It must not interrupt the assistant.
        let events = run([0.9, 0.1, 0.1, 0.1])
        XCTAssertFalse(events.contains(.confirmed))
        XCTAssertFalse(events.contains(.sustained))
        XCTAssertEqual(events.last, .ended(voicedFrames: 1, trailingSilenceFrames: 3))
    }

    func testThreeSpeechFramesDoNotInterruptButFourDo() {
        // Each frame is 256 ms. Barge-in waits about one second of voiced audio.
        let three = run([0.9, 0.9, 0.9, 0.1, 0.1, 0.1])
        XCTAssertFalse(three.contains(.sustained))

        let four = run([0.9, 0.9, 0.9, 0.9])
        XCTAssertEqual(four, [.started, .confirmed, .sustained])
    }

    func testSeparatedSpeechHitsDoNotAccumulateIntoBargeIn() {
        // Soft frames keep the utterance open but reset the uninterrupted run.
        let events = run([0.9, 0.4, 0.9, 0.4, 0.9, 0.4, 0.9, 0.0, 0.0, 0.0])
        XCTAssertFalse(events.contains(.confirmed))
        XCTAssertFalse(events.contains(.sustained))
        XCTAssertEqual(events.last, .ended(voicedFrames: 4, trailingSilenceFrames: 3))
    }

    func testTheLengthCapEndsAnEndlessUtteranceWithNoTrailingSilence() {
        var config = VoiceTurnDetector.Config()
        config.maxUtteranceFrames = 5
        let events = run([Float](repeating: 0.9, count: 5), config: config)
        XCTAssertEqual(events.last, .ended(voicedFrames: 5, trailingSilenceFrames: 0))
    }

    func testTheDetectorIsReusableAfterATurn() {
        let events = run([0.9, 0.9, 0.1, 0.1, 0.1, 0.9, 0.9, 0.1, 0.1, 0.1])
        XCTAssertEqual(events.filter { $0 == .started }.count, 2)
    }

    // MARK: - VoiceCapturePipeline

    private actor ScriptedClassifier: VoiceFrameClassifying {
        private var script: [Float]
        init(_ script: [Float]) { self.script = script }
        func probability(for frame: [Float]) async throws -> Float {
            script.isEmpty ? 0 : script.removeFirst()
        }
        func reset() async {}
    }

    private func frame(_ value: Float) -> [Float] {
        [Float](repeating: value, count: VoiceCapturePipeline.frameSize)
    }

    func testIntermittentBackgroundAfterSpeechHandsOffOnceWithoutClipping() async {
        let pipeline = VoiceCapturePipeline(classifier: ScriptedClassifier(
            [0.9, 0.9, 0.1, 0.46, 0.1, 0.45, 0.1, 0.1, 0.1]
        ))
        var events: [VoiceCaptureEvent] = []
        for value: Float in [0.1, 0.1, 0, 0.05, 0, 0.05, 0] {
            events += await pipeline.ingest(frame(value))
        }
        guard case .utterance(let samples, let voiced, _)? = events.last else {
            return XCTFail("Expected handoff by the fifth pause frame")
        }
        XCTAssertEqual(voiced, 2)
        XCTAssertEqual(samples.count, 7 * VoiceCapturePipeline.frameSize)
        XCTAssertEqual(events.filter { $0 == .speechResumed }.count, 2)
        let remaining = await pipeline.ingest(frame(0) + frame(0))
        XCTAssertTrue(remaining.isEmpty)
    }

    func testResumedSpeechClearsEarlierSilenceVotes() {
        for continuation: [Float] in [[0.9], [0.45, 0.45]] {
            var detector = VoiceTurnDetector()
            for score: Float in [0.9, 0.9, 0.1, 0.1] + continuation + [0.1, 0.1] {
                _ = detector.ingest(probability: score, power: score > 0.6 ? 0.01 : 0.0025)
                XCTAssertTrue(detector.isInSpeech)
            }
        }
    }

    func testMixedPausePreservesNormalVolumeSpeechAndInterviewTiming() {
        for interview in [false, true] {
            var config = VoiceTurnDetector.Config.default
            if interview { config.endSilenceFrames = 6 }
            var detector = VoiceTurnDetector(config: config)
            for score: Float in [0.9, 0.9, 0.1, 0.45, 0.1, 0.45, 0.1] {
                let power: Float = interview && score < 0.6 ? 0.0025 : 0.01
                _ = detector.ingest(probability: score, power: power)
            }
            XCTAssertTrue(detector.isInSpeech)
        }
    }

    func testShortIntentionalTurnEmitsAnUtteranceWithLeadInAndOneTrailingFrame() async {
        // Frames: silence, speech, speech, silence x3.
        let pipeline = VoiceCapturePipeline(classifier: ScriptedClassifier([0.0, 0.9, 0.9, 0.0, 0.0, 0.0]))
        var events: [VoiceCaptureEvent] = []
        for value: Float in [0.1, 0.2, 0.3, 0.4, 0.5, 0.6] {
            events += await pipeline.ingest(frame(value))
        }
        guard case .utterance(let samples, let voicedFrames, _)? = events.last else {
            return XCTFail("expected an utterance, got \(events)")
        }
        XCTAssertEqual(events.first, .speechStarted)
        XCTAssertFalse(events.contains(.sustainedSpeech), "A short reply should not barge in over the assistant")
        XCTAssertEqual(voicedFrames, 2)
        // Lead-in frame + 2 speech frames + 1 of the 3 trailing silent frames.
        XCTAssertEqual(samples.count, 4 * VoiceCapturePipeline.frameSize)
        XCTAssertEqual(samples.first, 0.1)
        XCTAssertEqual(samples.last, 0.4)
    }

    func testOneFrameSoundNeverBecomesAnUtteranceForTranscription() async {
        let pipeline = VoiceCapturePipeline(classifier: ScriptedClassifier([0.9, 0.0, 0.0, 0.0]))
        var events: [VoiceCaptureEvent] = []
        for value: Float in [0.3, 0.0, 0.0, 0.0] {
            events += await pipeline.ingest(frame(value))
        }
        XCTAssertEqual(events, [], "An isolated sound must neither show the user-speaking UI nor reach STT")
    }

    func testSeparatedSpeechHitsDoNotConfirmAUserTurn() async {
        let pipeline = VoiceCapturePipeline(classifier: ScriptedClassifier([0.9, 0.4, 0.9, 0.0, 0.0, 0.0]))
        var events: [VoiceCaptureEvent] = []
        for _ in 0..<6 { events += await pipeline.ingest(frame(0.2)) }
        XCTAssertEqual(events, [], "Two isolated hits must not create a user-speaking state or an STT request")
    }

    func testThePipelineBuffersPartialFrames() async {
        let pipeline = VoiceCapturePipeline(classifier: ScriptedClassifier([0.9, 0.9]))
        let half = [Float](repeating: 0, count: VoiceCapturePipeline.frameSize / 2)
        let first = await pipeline.ingest(half)
        let second = await pipeline.ingest(half)
        XCTAssertEqual(first, [])
        XCTAssertEqual(second, [])
        let third = await pipeline.ingest(frame(0.5))
        XCTAssertEqual(third, [.speechStarted])
    }

    func testAMutedPipelineIgnoresAudio() async {
        let pipeline = VoiceCapturePipeline(classifier: ScriptedClassifier([0.9, 0.9]))
        await pipeline.setMuted(true)
        let events = await pipeline.ingest(frame(0.5) + frame(0.5))
        XCTAssertEqual(events, [])
    }

    // MARK: - VoiceSentenceChunker

    func testPersonalOpeningStartsBeforeLongSentenceFinishes() {
        var chunker = VoiceSentenceChunker(personalVoice: true)
        XCTAssertEqual(chunker.feed("Tell me about the last ti"), [])
        XCTAssertEqual(chunker.feed("me you felt"), ["Tell me about the last time"])
        XCTAssertEqual(chunker.feed(" a little more comfortable with this idea"), [])
        XCTAssertEqual(chunker.flush(), "you felt a little more comfortable with this idea")
        XCTAssertNil(chunker.flush())
    }

    func testPersonalOpeningKeepsEarlierPausesAndShortReplies() {
        var chunker = VoiceSentenceChunker(personalVoice: true)
        XCTAssertEqual(chunker.feed("Good morning, how did you sleep last night?"), ["Good morning,"])
        XCTAssertEqual(chunker.flush(), "how did you sleep last night?")
        var short = VoiceSentenceChunker(personalVoice: true)
        XCTAssertEqual(short.feed("Did you run 3.5 miles this morning? Tell me more."), ["Did you run 3.5 miles this morning?"])
        XCTAssertEqual(short.flush(), "Tell me more.")
    }

    func testStockOpeningWaitsForPunctuation() {
        var chunker = VoiceSentenceChunker(openingPhrase: true)
        XCTAssertEqual(chunker.feed("Tell me about the last time you felt"), [])
    }

    func testSentencesAreReleasedAsTheyComplete() {
        var chunker = VoiceSentenceChunker()
        XCTAssertEqual(chunker.feed("That sounds like a "), [])
        XCTAssertEqual(chunker.feed("heavy week. What part "), ["That sounds like a heavy week."])
        XCTAssertEqual(chunker.feed("stayed with you?"), [])
        XCTAssertEqual(chunker.flush(), "What part stayed with you?")
        XCTAssertNil(chunker.flush())
    }

    func testAVeryShortSentenceIsJoinedToTheNext() {
        var chunker = VoiceSentenceChunker()
        XCTAssertEqual(chunker.feed("Hi. I read what you wrote today. "), ["Hi. I read what you wrote today."])
    }

    func testDecimalsAndAbbreviationsMidTokenDoNotSplit() {
        var chunker = VoiceSentenceChunker()
        XCTAssertEqual(chunker.feed("You ran 3.5 kilometres today! Nice. "), ["You ran 3.5 kilometres today!"])
        XCTAssertEqual(chunker.flush(), "Nice.")
    }

    func testAClosingQuoteStaysWithItsSentence() {
        var chunker = VoiceSentenceChunker()
        XCTAssertEqual(
            chunker.feed("You wrote \"I finally feel rested.\" That matters. "),
            ["You wrote \"I finally feel rested.\"", "That matters."]
        )
    }

    // MARK: - VoiceTurnRequest

    private func encoded(_ request: VoiceTurnRequest) throws -> [String: Any] {
        let data = try JSONEncoder().encode(request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testTheRequestCarriesContextAndHistoryAndNeverAKey() throws {
        let context = VoiceCallContext(
            name: "Konrad", bio: "A builder.", profile: ["goals": "ship it"],
            todayContext: "TODAY", ragContext: "TURN-RAG", focalEntry: "FOCAL", memoryContext: "MEMORY"
        )
        let history = [
            ChatMessage(role: .assistant, text: "Hi, Konrad."),
            ChatMessage(role: .user, text: "Hey."),
        ]
        let request = VoiceTurnRequest(
            chatId: "c1", message: "What did I write?", history: history,
            context: context, now: "2026-11-15 10:00 JST"
        )
        let json = try encoded(request)

        XCTAssertEqual(json["useConversationModel"] as? Bool, true)
        XCTAssertEqual(json["message"] as? String, "What did I write?")
        XCTAssertEqual(json["ragContext"] as? String, "TURN-RAG")
        XCTAssertEqual(json["todayContext"] as? String, "TODAY")
        XCTAssertEqual(json["memoryContext"] as? String, "MEMORY")
        XCTAssertEqual(json["focalEntry"] as? String, "FOCAL")
        XCTAssertEqual(json["now"] as? String, "2026-11-15 10:00 JST")
        let turns = try XCTUnwrap(json["history"] as? [[String: String]])
        XCTAssertEqual(turns, [["role": "assistant", "content": "Hi, Konrad."], ["role": "user", "content": "Hey."]])
        // The whole point of the local path: no key and no audio on the wire.
        XCTAssertNil(json["dek"])
        XCTAssertNil(json["audio"])
    }

    func testRequestPreservesEveryPriorMessageAndUsesFullHistoryRoute() {
        let history = (0..<50).map { ChatMessage(role: $0 % 2 == 0 ? .user : .assistant, text: "m\($0)") }
        let request = VoiceTurnRequest(chatId: "c1", message: "next", history: history, context: nil, now: "now")
        XCTAssertEqual(request.history.map(\.content), history.map(\.text))
        XCTAssertEqual(request.endpoint, "/v1/ai/voice-turn/full")
        XCTAssertEqual(request.history.last?.content, "m49")
    }

    func testLocalNowStampFormat() {
        let date = Date(timeIntervalSince1970: 1_784_000_000)
        let stamp = VoiceCallClock.localNowStamp(date, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(stamp, "2026-07-14 03:33 GMT")
    }

    func testOpeningTurnEncodesIsOpeningAndRecentThreads() throws {
        let context = VoiceCallContext(
            name: "Konrad", bio: "", profile: [:], todayContext: "TODAY",
            ragContext: "RAG", focalEntry: nil, memoryContext: "MEM",
            recentThreads: "- 2026-12-01 (Launch): ship v1.1"
        )
        let request = VoiceTurnRequest(
            chatId: "c1", message: "", history: [], context: context,
            now: "2026-12-02 22:00 MYT", isOpening: true
        )
        let json = try encoded(request)
        XCTAssertEqual(json["isOpening"] as? Bool, true)
        XCTAssertEqual(json["message"] as? String, "")
        XCTAssertEqual(json["recentThreads"] as? String, "- 2026-12-01 (Launch): ship v1.1")
    }

    func testChatSearchEntriesProjectsChatsWithPrefixedIdsAndSkipsCurrent() {
        let now = Date(timeIntervalSince1970: 1_784_000_000)
        let voiceChat = Chat(id: "v1", userId: "u1", kind: .voice, title: "Morning walk", createdAt: now, lastMessageAt: now)
        let currentChat = Chat(id: "c2", userId: "u1", kind: .text, title: "Current", createdAt: now, lastMessageAt: now)
        let msgs = [
            ChatMessage(role: .assistant, text: "Hey!", createdAt: now),
            ChatMessage(role: .user, text: "Thinking about Tokyo.", createdAt: now.addingTimeInterval(5)),
        ]
        let projected = Model1Requests.chatSearchEntries(
            from: [(voiceChat, msgs), (currentChat, msgs)],
            excludingChatId: "c2"
        )
        XCTAssertEqual(projected.count, 1)
        XCTAssertEqual(projected[0].id, "chat:v1")
        XCTAssertEqual(projected[0].type, .voice)
        XCTAssertTrue(projected[0].content.contains("User: Thinking about Tokyo."))
        let recent = Model1Requests.chatSearchEntries(from: [(voiceChat, msgs)], recentUserTurnOnly: true)
        XCTAssertEqual(recent.first?.content, "Thinking about Tokyo.")
        XCTAssertEqual(recent.first?.createdAt, msgs.last?.createdAt)

    }
}
