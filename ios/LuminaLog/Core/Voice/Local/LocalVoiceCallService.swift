import AVFoundation
import Foundation
import OSLog
import UIKit

/// A voice call whose speech runs on the iPhone.
///
/// Speech recognition and playback run on device. The pinned conversation
/// selects either hosted context and replies or entirely local MLX inference.
@MainActor
final class LocalVoiceCallService: VoiceCallService {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "voice")

    private let api: ProxyAPIClient
    private let ai: AIService
    private let media: MediaUploader?
    private let chats: ChatRepository?
    private let makeAudio: () -> any VoiceCallAudio
    private let engineProvider: LocalVoiceEngineProviding
    private let requestMicPermission: () async -> Bool
    private let broadcaster = VoiceCallEventBroadcaster()
    private let levelBroadcaster = VoiceAudioLevelBroadcaster()

    private static var recordingSaves: [String: Task<Void, Never>] = [:]

    static func waitForRecordingSave(chatId: String) async {
        await recordingSaves[chatId]?.value
    }

    // Per-call state.
    private var audio: (any VoiceCallAudio)?
    private var recorder: VoiceCallRecorder?
    private var pipeline: VoiceCapturePipeline?
    private var engines: LocalVoiceEngineSet?
    private var captureTask: Task<Void, Never>?
    private var turnTask: Task<Void, Never>?
    private var activeSynthesis: Task<Void, Never>?
    private var conversation: VoiceCallConversation?
    private var chatId: String { conversation?.chat.id ?? "" }
    private var initialContext: Task<VoiceCallContext?, Error>?
    private var voiceWarmup: Task<Void, Never>?
    /// What both sides actually said and heard, in order. Sent as history.
    private var history: [ChatMessage] = []
    /// Bumped whenever the current reply is superseded (interruption, new turn,
    /// hang-up). Every await in a turn re-checks it before touching state.
    private var generation = 0
    /// True from the end of a user utterance until the reply finishes playing.
    private var assistantActive = false
    /// True once audio playback has actually started for the current turn.
    /// Distinguishes model thinking from playback: confirmed speech can take
    /// the floor while thinking; playback requires sustained speech to barge in.
    private var isPlaybackActive = false
    /// The part of the current reply that has started playing.
    private var turnPromptDetails: PromptDetails?
    private var spokenText = ""
    /// Effective TTS voices for clips whose playback started in this reply.
    private var spokenVoiceIDs: [String] = []
    private var speakingServiceNotice = false
    /// Audio of a turn that was cut off before it was transcribed (the user kept
    /// talking). Prepended to the next utterance so nothing they said is lost.
    private var carriedSamples: [Float] = []
    /// Only the current uninterrupted pause can supply the final transcript.
    private var tentativeSTT: (samples: [Float], task: Task<VoiceTranscript?, Never>)?
    /// Pause repeated local failures until an explicit retry.
    private var consecutiveNeuralFailures = 0
    /// Hosted warm-up voice bookkeeping for the current call.
    private var hostedVoiceFailures = 0
    private var hostedVoiceSentences = 0
    private static let maxConsecutiveNeuralFailures = 3
    private var lastStatusLine = ""
    private var memoryObserver: NSObjectProtocol?
    /// Set when the call is one sitting of the Life Story Interview.
    private var sitting: LifeInterviewSitting?
    /// The question the interviewer is on, as last reported by the server.
    private var interviewItem: String?

    /// Turn-taking for an interview: people pause to remember, so wait about
    /// 1.5 s of silence (6 frames) before treating the answer as finished.
    static let interviewTurnConfig: VoiceTurnDetector.Config = {
        var config = VoiceTurnDetector.Config.default
        config.endSilenceFrames = 6
        return config
    }()

    init(
        api: ProxyAPIClient,
        ai: AIService,
        media: MediaUploader? = nil,
        chats: ChatRepository? = nil,
        engineProvider: LocalVoiceEngineProviding = LocalVoiceEngines.shared,
        makeAudio: @escaping () -> any VoiceCallAudio = { VoiceAudioIO() },
        requestMicPermission: @escaping () async -> Bool = {
            await AVAudioApplication.requestRecordPermission()
        }
    ) {
        self.api = api
        self.ai = ai
        self.media = media
        self.chats = chats
        self.makeAudio = makeAudio
        self.engineProvider = engineProvider
        self.requestMicPermission = requestMicPermission
        // Models stay loaded between calls so the second call connects at once.
        // Give the memory back if the system asks while no call is live.
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.conversation == nil else { return }
                CallPreparation.shared.invalidate()
                await self.engineProvider.unload()
            }
        }
    }

    deinit {
        if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
    }

    // MARK: - VoiceCallService

    var events: AsyncStream<VoiceCallEvent> {
        broadcaster.makeStream()
    }

    var audioLevels: AsyncStream<VoiceAudioLevels> {
        levelBroadcaster.makeStream()
    }

    func startCall(conversation: VoiceCallConversation, interview: LifeInterviewSitting?) async throws {
        try conversation.checkAccount()
        guard self.conversation == nil else { throw VoiceCallError.callConfigFailed("A call is already active.") }
        _ = try api.modelSettings?.headers(for: conversation.chat.userId)
        resetCallState()
        self.conversation = conversation
        sitting = interview
        interviewItem = interview?.startItem
        let callGeneration = generation
        var connected = false
        defer {
            if !connected, generation == callGeneration { resetCallState() }
        }
        broadcaster.send(.preparing("Checking microphone access…"))
        let allowed = await requestMicPermission()
        try conversation.checkAccount()
        guard callGeneration == generation else { throw CancellationError() }
        guard allowed else { throw VoiceCallError.microphonePermissionDenied }
        broadcaster.send(.connecting)
        let chatId = conversation.chat.id

        if let interview {
            guard let chats else { throw ConversationHistoryError.incomplete }
            broadcaster.send(.preparing("Restoring interview history…"))
            let restored = try await chats.conversationHistory(chatId: chatId, interviewId: interview.interviewId)
            try conversation.checkAccount()
            guard generation == callGeneration else { throw CancellationError() }
            history = restored
        }

        // Context and models load side by side. The context is plaintext built on
        // device (profile, today's entries, user memory, focal entry, retrieval).
        initialContext = Task { [ai] in
            try await conversation.hostedContext {
                try await ai.hostedConversationContext(for: conversation.chat, message: nil, history: [], interview: interview != nil)
            }
        }
        // Starting the stream does not require an audio session. On exit,
        // release any waiter. Failed setup also invalidates the generation.
        let (audioReady, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        if interview == nil {
            turnTask = Task { [weak self] in
                await self?.runOpeningTurn(generation: callGeneration, audioReady: audioReady)
            }
        }
        let engines: LocalVoiceEngineSet
        do {
            engines = try await engineProvider.prepare { [weak self] line in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrent(callGeneration), line != self.lastStatusLine else { return }
                    self.lastStatusLine = line
                    self.broadcaster.send(.preparing(line))
                }
            }
        } catch {
            try conversation.checkAccount()
            guard generation == callGeneration else { throw CancellationError() }
            Self.logger.error("speech models failed to load: \(error.localizedDescription, privacy: .public)")
            let message = "The on-device speech models couldn't be loaded. Check your connection for the first download, then try again."
            broadcaster.send(.failed(message: message))
            throw VoiceCallError.callConfigFailed(message)
        }
        try conversation.checkAccount()
        // The user may have hung up while the models were loading.
        guard callGeneration == generation else { throw CancellationError() }

        broadcaster.send(.preparing("Starting microphone…"))
        let audio = makeAudio()
        let recorder = VoiceCallRecorder(callId: chatId)
        let smartTurn: SmartTurn? = interview == nil ? .shared : nil
        if let smartTurn { Task { await smartTurn.prepare() } }
        let pipeline = VoiceCapturePipeline(
            classifier: engines.classifier,
            config: interview == nil ? .default : Self.interviewTurnConfig,
            smartTurn: smartTurn
        )
        await pipeline.reset()
        try conversation.checkAccount()
        guard generation == callGeneration else { throw CancellationError() }
        let microphone = audio.microphone()
        audio.onInterruption = { [weak self] in
            Task { @MainActor [weak self] in
                guard self?.conversation?.chat.id == chatId else { return }
                self?.endForInterruption()
            }
        }
        audio.onUserAudio = { samples in
            recorder.appendUser(samples)
        }
        audio.onAssistantAudio = { samples in
            recorder.appendAssistant(samples)
        }
        audio.onAudioLevels = { [levelBroadcaster] levels in
            levelBroadcaster.send(levels)
        }
        recorder.start()
        do {
            try audio.start()
        } catch {
            Self.logger.error("audio start failed: \(error.localizedDescription, privacy: .public)")
            audio.stop()
            recorder.discard()
            let message = "The microphone couldn't be started. Close other apps using it and try again."
            broadcaster.send(.failed(message: message))
            throw VoiceCallError.callConfigFailed(message)
        }
        self.audio = audio
        self.recorder = recorder
        self.pipeline = pipeline
        self.engines = engines
        // Until the recognizer is in memory, finished utterances are transcribed
        // by the server. Detection stays on the phone either way.
        if let warmup = engines.speechToText as? WarmupSpeechToText {
            let api = self.api
            warmup.setRemote { samples in
                try await HostedWarmupSpeech.transcribe(samples, sampleRate: VoiceCapturePipeline.sampleRate) { audio in
                    try await api.postRaw(path: HostedWarmupSpeech.path, body: audio, contentType: "audio/wav")
                }
            }
        }
        if CallVoicePreference.shared.selected == .device {
            CallVoicePreference.shared.reportEffective(.device)
        } else if let neural = engines.neuralVoice as? KokoroTextToSpeech {
            let choice = CallVoicePreference.shared.selected
            let thermal = ProcessInfo.processInfo.thermalState
            if thermal != .serious && thermal != .critical {
                // Recognition is resident now. Warm playback alongside retrieval
                // and the opening reply; the first sentence joins this same load.
                CallVoicePreference.shared.beginWarmup(choice)
                let recognition = engines.speechToText as? WarmupSpeechToText
                voiceWarmup = Task {
                    // One large model at a time: loading the voice while the
                    // recognizer is still loading doubles peak memory mid-call.
                    // The hosted voice speaks until both are in memory.
                    await recognition?.localSettled()
                    guard !Task.isCancelled else { return }
                    if choice == .personal {
                        _ = try? await PocketCallSpeaker.shared.prepare()
                    } else {
                        _ = try? await neural.prepareVoice(choice)
                    }
                    guard !Task.isCancelled else { return }
                    CallVoicePreference.shared.finishWarmup()
                }
            }
        }

        captureTask = Task { [weak self] in
            for await chunk in microphone {
                let captured = await pipeline.ingest(chunk)
                guard let self, !Task.isCancelled, (try? conversation.checkAccount()) != nil else { return }
                for event in captured { self.handle(event) }
            }
        }

        connected = true
        broadcaster.send(.connected)

        assistantActive = true
        isPlaybackActive = false
        if let openingLine = interview?.openingLine {
            // Life Story Interview uses its scripted opening line locally.
            turnTask = Task { [weak self] in
                await self?.speak(lines: [openingLine], generation: callGeneration, addToHistory: true)
            }
        } else {
            broadcaster.send(.assistantSpeaking(partial: nil))
        }
    }

    func invalidateAccount() {
        for task in Self.recordingSaves.values { task.cancel() }
        resetCallState()
    }

    private func isCurrent(_ version: Int) -> Bool {
        guard let conversation, generation == version else { return false }
        return (try? conversation.checkAccount()) != nil
    }

    func endCall() async {
        guard let conversation else { return }
        guard (try? conversation.checkAccount()) != nil else { invalidateAccount(); return }
        commitAssistantMessage()
        let finishedRecorder = teardown(discardRecording: false)
        broadcaster.send(.ended(reason: nil))
        persistRecording(recorder: finishedRecorder, conversation: conversation)
    }

    func setMuted(_ muted: Bool) {
        if muted { discardTentativeSTT() }
        audio?.setMuted(muted)
        guard let pipeline else { return }
        Task { await pipeline.setMuted(muted) }
    }

    // MARK: - Capture events

    private func discardTentativeSTT() {
        tentativeSTT?.task.cancel()
        tentativeSTT = nil
    }

    private func handle(_ event: VoiceCaptureEvent) {
        switch event {
        case .speechStarted:
            // Confirmed speech while the model is thinking belongs to the user.
            // Waiting for playback here dropped the opening/next utterance on
            // slower devices. There is no assistant audio to echo at this point;
            // the capture pipeline has already rejected isolated VAD blips.
            if assistantActive && !isPlaybackActive {
                interrupt()
            } else if !assistantActive {
                broadcaster.send(.userSpeaking)
            }

        case .sustainedSpeech:
            // Deliberate speech over the assistant: stop talking and listen.
            // Thinking-phase speech was already accepted when confirmed above.
            if assistantActive && isPlaybackActive { interrupt() }

        case .tentativeEnd(let samples):
            discardTentativeSTT()
            // Never speculate through the hosted warm-up path. Once ready,
            // this wrapper always routes to the same local recognizer.
            guard sitting == nil, !assistantActive, carriedSamples.isEmpty,
                  let local = engines?.speechToText as? WarmupSpeechToText,
                  local.isLocalReady else { return }
            tentativeSTT = (samples, Task {
                guard !Task.isCancelled else { return nil }
                return try? await local.recognize(samples)
            })

        case .speechResumed:
            discardTentativeSTT()

        case .utterance(let samples, _, let peakSpeech):
            // Still active here means the sound was too short to interrupt
            // ("mm-hm", a cough): let the reply carry on.
            guard !assistantActive else { return }
            startTurn(samples, peakSpeech: peakSpeech)
        }
    }

    /// The user spoke over the reply (or over the thinking pause).
    private func interrupt() {
        CallVoicePreference.shared.cancelRecovery()
        Self.logger.log("barge-in, spokenChars=\(self.spokenText.count, privacy: .public)")
        generation += 1
        turnTask?.cancel()
        activeSynthesis?.cancel()
        activeSynthesis = nil
        audio?.stopPlayback()
        // Record what was actually heard, so the next turn's history matches reality.
        commitAssistantMessage()
        assistantActive = false
        isPlaybackActive = false
        broadcaster.send(.userSpeaking)
    }

    private func startTurn(_ samples: [Float], peakSpeech: Float) {
        generation += 1
        let turnGeneration = generation
        // A resumed turn includes earlier audio whose score is no longer available.
        let peak = carriedSamples.isEmpty && sitting == nil ? peakSpeech : nil
        let audioSamples = carriedSamples + samples
        if let tentativeSTT, tentativeSTT.samples != audioSamples { discardTentativeSTT() }
        let early = tentativeSTT?.task
        tentativeSTT = nil
        carriedSamples = audioSamples
        assistantActive = true
        isPlaybackActive = false
        spokenText = ""
        turnPromptDetails = nil
        spokenVoiceIDs = []
        broadcaster.send(.assistantSpeaking(partial: nil))
        let previousTurn = turnTask
        turnTask = Task { [weak self] in
            await previousTurn?.value
            guard let self, isCurrent(turnGeneration) else {
                early?.cancel()
                return
            }
            await runTurn(audioSamples, early: early, peakSpeech: peak, generation: turnGeneration)
        }
    }

    /// Buffer opening sentences during setup. Only a connected call may play or report errors.
    private func runOpeningTurn(generation turnGeneration: Int, audioReady: AsyncStream<Void>) async {
        guard let conversation else { return }
        let turnStart = Date()
        let context: VoiceCallContext?
        do {
            context = try await initialContext?.value
        } catch {
            for await _ in audioReady {}
            if isCurrent(turnGeneration) { endGenerationFailure(reason: error.localizedDescription) }
            return
        }
        guard isCurrent(turnGeneration) else { return }
        let request = VoiceTurnRequest(
            chatId: chatId,
            message: "",
            history: [],
            context: context,
            now: VoiceCallClock.localNowStamp(),
            isOpening: true
        )

        let (sentences, sentenceFeed) = AsyncStream<String>.makeStream()
        let timings = TurnTimings(turnStart: turnStart)
        let playback = Task { [weak self] in
            for await _ in audioReady {}
            guard let self, isCurrent(turnGeneration) else { return }
            await play(sentences: sentences, generation: turnGeneration, timings: timings)
        }

        var chunker = VoiceSentenceChunker(openingPhrase: true)
        var receivedAny = false
        var terminalReason: String?
        do {
            try await conversation.consume(message: nil, history: [], hosted: {
                api.streamEvents(path: request.endpoint, body: request, forAccount: conversation.chat.userId)
            }) { chunk in
                guard isCurrent(turnGeneration) else { return }
                if let details = chunk.promptDetails { turnPromptDetails = details }
                guard let delta = chunk.delta, !delta.isEmpty else { return }
                receivedAny = true
                for sentence in chunker.feed(delta) { sentenceFeed.yield(sentence) }
            }
            if isCurrent(turnGeneration), let rest = chunker.flush() { sentenceFeed.yield(rest) }
        } catch {
            terminalReason = selectedModelFailure(error)
        }

        if !receivedAny && isCurrent(turnGeneration) {
            if terminalReason == nil {
                // A temporary connection failure is a service notice, never the
                // model's opening question or an assistant turn in its history.
                speakingServiceNotice = true
                turnPromptDetails = nil
                sentenceFeed.yield(VoiceTurnText.unreachableLine)
            }
        }
        sentenceFeed.finish()
        await playback.value
        guard isCurrent(turnGeneration) else { return }
        if let terminalReason {
            endGenerationFailure(reason: terminalReason)
            return
        }

        commitAssistantMessage()
        finishTurn(generation: turnGeneration)
    }

    // MARK: - One turn

    private func runTurn(_ samples: [Float], early: Task<VoiceTranscript?, Never>?, peakSpeech: Float?, generation turnGeneration: Int) async {
        guard let engines, let conversation else { return }
        let turnStart = Date()

        let transcript: VoiceTranscript?
        if let early, let result = await withTaskCancellationHandler(operation: {
            await early.value
        }, onCancel: { early.cancel() }), !result.text.isEmpty {
            transcript = result
        } else {
            guard isCurrent(turnGeneration) else { return }
            transcript = try? await engines.speechToText.recognize(samples)
        }
        guard isCurrent(turnGeneration) else { return }
        carriedSamples = []
        let sttMs = Self.milliseconds(since: turnStart)
        guard let transcript, !transcript.text.isEmpty, !transcript.isUncertainShortReply(peakSpeech: peakSpeech) else {
            finishTurn(generation: turnGeneration)
            return
        }

        let text = transcript.text
        let priorHistory = history
        let recognitionUsage = engines.speechToText.modelIdentifier.map {
            ConversationModelUsage(speechToTextModelID: $0)
        }
        let userMessage = ChatMessage(role: .user, text: text, modelUsage: recognitionUsage)
        guard finalize(userMessage) else { return }

        let ragStart = Date()
        let context: VoiceCallContext?
        do {
            if sitting != nil {
                context = try await initialContext?.value
            } else {
                context = try await conversation.hostedContext {
                    try await ai.hostedConversationContext(for: conversation.chat, message: text, history: priorHistory, interview: false)
                }
            }
        } catch {
            if isCurrent(turnGeneration) { endGenerationFailure(reason: error.localizedDescription) }
            return
        }
        guard isCurrent(turnGeneration) else { return }
        let ragMs = Self.milliseconds(since: ragStart)
        var request = VoiceTurnRequest(
            chatId: chatId,
            message: text,
            history: priorHistory,
            context: context,
            now: VoiceCallClock.localNowStamp(),
            interview: sitting.map {
                VoiceTurnRequest.Interview(
                    section: $0.section.key,
                    item: interviewItem ?? $0.startItem,
                    resumed: $0.resumed
                )
            }
        )

        let (sentences, sentenceFeed) = AsyncStream<String>.makeStream()
        let timings = TurnTimings(turnStart: turnStart)
        let playback = Task { [weak self] in
            await self?.play(sentences: sentences, generation: turnGeneration, timings: timings)
        }

        var chunker = VoiceSentenceChunker(openingPhrase: CallVoicePreference.shared.selected == .personal)
        var receivedAny = false
        var pendingProgress: VoiceReplyChunk.InterviewProgress?
        var terminalReason: String?
        let requestStart = Date()
        var firstTokenMs = -1
        do {
            try await conversation.consume(message: userMessage, history: priorHistory, hosted: {
                api.streamEvents(path: request.endpoint, body: request, forAccount: conversation.chat.userId)
            }) { chunk in
                guard isCurrent(turnGeneration) else { return }
                if let details = chunk.promptDetails { turnPromptDetails = details }
                if let progress = chunk.interview {
                    pendingProgress = progress
                }
                guard let delta = chunk.delta, !delta.isEmpty else { return }
                if !receivedAny {
                    receivedAny = true
                    firstTokenMs = Self.milliseconds(since: requestStart)
                }
                for sentence in chunker.feed(delta) { sentenceFeed.yield(sentence) }
            }
            if isCurrent(turnGeneration), let rest = chunker.flush() { sentenceFeed.yield(rest) }
        } catch {
            terminalReason = selectedModelFailure(error)
            if case ProxyAPIError.httpError(let status, _) = error {
                if status == 413 {
                    terminalReason = "The full conversation is too long for the model. Your words are saved."
                } else if status == 404 && request.history.count > 40 {
                    terminalReason = "The server cannot process this full conversation yet. Your words are saved. Resume after the server is updated."
                }
            }
        }

        let failed = (!receivedAny || terminalReason != nil) && isCurrent(turnGeneration)
        if failed {
            speakingServiceNotice = true
            sentenceFeed.yield(terminalReason ?? VoiceTurnText.unreachableLine)
        }
        sentenceFeed.finish()
        await playback.value
        guard isCurrent(turnGeneration) else { return }

        // Timings only, never content: this is the latency table for the device spike.
        Self.logger.log(
            "turn sttMs=\(sttMs, privacy: .public) ragMs=\(ragMs, privacy: .public) firstTokenMs=\(firstTokenMs, privacy: .public) firstAudioMs=\(timings.firstAudioMs, privacy: .public) audioSec=\(Double(samples.count) / VoiceAudioIO.captureSampleRate, format: .fixed(precision: 1), privacy: .public) failed=\(failed, privacy: .public)"
        )

        if failed {
            // The spoken failure notice is outside the participant dialogue.
            spokenText = ""
            spokenVoiceIDs = []
            speakingServiceNotice = false
            if let terminalReason {
                let savedRecording = teardown(discardRecording: false)
                broadcaster.send(.ended(reason: terminalReason))
                persistRecording(recorder: savedRecording, conversation: conversation)
                return
            }
        } else {
            commitAssistantMessage()
            if isCurrent(turnGeneration), let progress = pendingProgress {
                if let item = progress.item { interviewItem = item }
                broadcaster.send(.interviewProgress(item: progress.item, sectionComplete: progress.sectionComplete))
            }
        }
        finishTurn(generation: turnGeneration)
    }

    private func selectedModelFailure(_ error: Error) -> String? {
        if let error = error as? AIModelSettingsError { return error.localizedDescription }
        if case ProxyAPIError.selectedVoiceUnavailable = error { return error.localizedDescription }
        return nil
    }

    private func endGenerationFailure(reason: String = "The reply could not be generated. Please try again.") {
        guard let conversation else { return }
        commitAssistantMessage()
        let saved = teardown(discardRecording: false)
        persistRecording(recorder: saved, conversation: conversation)
        broadcaster.send(.ended(reason: reason))
    }

    /// Speaks fixed lines (the greeting) outside the request flow.
    private func speak(lines: [String], generation turnGeneration: Int, addToHistory: Bool) async {
        let (sentences, feed) = AsyncStream<String>.makeStream()
        lines.forEach { feed.yield($0) }
        feed.finish()
        spokenText = ""
        turnPromptDetails = nil
        spokenVoiceIDs = []
        await play(sentences: sentences, generation: turnGeneration, timings: TurnTimings(turnStart: Date()))
        guard isCurrent(turnGeneration) else { return }
        if addToHistory { commitAssistantMessage() }
        finishTurn(generation: turnGeneration)
    }

    private typealias SpeechClip = (text: String, samples: [Float], voiceID: String?,
                                    remaining: AsyncThrowingStream<[Float], Error>?)

    /// Start with three 80 ms frames to absorb jitter. Retain quiet lead-in,
    /// but do not hand off a silent clip or retry a partially heard sentence.
    private func streamPersonal(_ sentence: String, generation version: Int,
                                into clips: AsyncStream<SpeechClip>.Continuation) async -> Bool {
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .serious, thermal != .critical, engines?.neuralVoice != nil,
              let owner = conversation?.chat.userId else { return false }
        let (tail, feed) = AsyncThrowingStream<[Float], Error>.makeStream()
        var started = false
        let start = Date()
        func begin(_ samples: [Float]) {
            started = true
            CallVoicePreference.shared.reportEffective(.personal)
            clips.yield((sentence, samples, "pocket-tts:personal", tail))
            Self.logger.info("Pocket first buffer ms=\(Self.milliseconds(since: start), privacy: .public)")
        }
        do {
            let text = VoiceTurnText.sanitizeForSpeech(sentence)
            let frames = try await PocketCallSpeaker.shared.callFrames(text, owner: owner)
            var initial = [Float]()
            for try await frame in frames {
                guard !Task.isCancelled, isCurrent(version), PersonalCallVoice.owner == owner else {
                    throw CancellationError()
                }
                guard !frame.samples.isEmpty else { continue }
                if started {
                    if case .terminated = feed.yield(frame.samples) { throw CancellationError() }
                } else {
                    initial.append(contentsOf: frame.samples)
                    if initial.count >= 5760, VoiceAudioMeter.normalizedLevel(for: initial) > 0 {
                        begin(initial)
                    }
                }
            }
            if !started {
                guard !Task.isCancelled, isCurrent(version), PersonalCallVoice.owner == owner,
                      VoiceAudioMeter.normalizedLevel(for: initial) > 0 else { return false }
                begin(initial)
            }
            feed.finish()
            return true
        } catch {
            feed.finish(throwing: error)
            return started
        }
    }

    /// Synthesizes sentences one ahead of playback, so the gap between sentences
    /// is the audio hand-off and not the synthesis time.
    private func play(sentences: AsyncStream<String>, generation turnGeneration: Int, timings: TurnTimings) async {
        guard let audio else { return }
        // A voice change made in the sheet waits for the next reply.
        let selected = CallVoicePreference.shared.selected
        let (clips, clipFeed) = AsyncStream<SpeechClip>.makeStream()

        let synthesis = Task { [weak self] in
            defer { clipFeed.finish() }
            var replyVoice: CallVoiceChoice?
            for await sentence in sentences {
                guard let self, self.isCurrent(turnGeneration) else { break }
                guard !VoiceTurnText.sanitizeForSpeech(sentence).isEmpty else { continue }
                // If hosted speech fails, wait for the selected voice or an explicit override.
                if replyVoice == nil, CallVoicePreference.shared.warming == selected {
                    if self.hostedVoiceAvailable(for: selected),
                       let clip = await self.synthesizeHosted(sentence, voice: selected, generation: turnGeneration) {
                        clipFeed.yield((sentence, clip.samples, clip.voiceID, nil))
                        continue
                    }
                }
                guard !Task.isCancelled, self.isCurrent(turnGeneration) else { break }
                if replyVoice == nil {
                    replyVoice = await CallVoicePreference.shared.replyVoice(for: selected)
                }
                while let voice = replyVoice, !Task.isCancelled, self.isCurrent(turnGeneration) {
                    if voice == .personal {
                        if await self.streamPersonal(sentence, generation: turnGeneration, into: clipFeed) { break }
                    } else if let clip = await self.synthesize(sentence, voice: voice, generation: turnGeneration) {
                        clipFeed.yield((sentence, clip.samples, clip.voiceID, nil))
                        break
                    }
                    guard !Task.isCancelled, self.isCurrent(turnGeneration) else { return }
                    guard voice.isNeural else {
                        timings.synthesisFailed = true
                        return
                    }
                    // Preserve the failed sentence and the order of all queued audio.
                    guard let retry = await CallVoicePreference.shared.waitForRecovery(of: voice),
                          !Task.isCancelled, self.isCurrent(turnGeneration) else { return }
                    replyVoice = retry
                    self.consecutiveNeuralFailures = 0
                    self.hostedVoiceFailures = 0
                }
            }
        }

        activeSynthesis = synthesis
        defer {
            synthesis.cancel()
            if generation == turnGeneration { activeSynthesis = nil }
        }
        for await clip in clips {
            guard isCurrent(turnGeneration) else { break }
            if timings.firstAudioMs < 0 { timings.firstAudioMs = Self.milliseconds(since: timings.turnStart) }
            func startedPlaying() {
                guard isCurrent(turnGeneration) else { return }
                if !isPlaybackActive {
                    let elapsed = Self.milliseconds(since: timings.turnStart)
                    Self.logger.log("first mixer output ms=\(elapsed, privacy: .public)")
                }
                isPlaybackActive = true
                spokenText = spokenText.isEmpty ? clip.text : spokenText + " " + clip.text
                if let voiceID = clip.voiceID, !spokenVoiceIDs.contains(voiceID) { spokenVoiceIDs.append(voiceID) }
                broadcaster.send(.assistantSpeaking(partial: spokenText))
            }
            let played: Bool
            if let tail = clip.remaining {
                played = await audio.playStream(clip.samples, remaining: tail, onStart: startedPlaying)
            } else {
                played = await audio.play(clip.samples, onStart: startedPlaying)
            }
            guard played else {
                if isCurrent(turnGeneration) { endGenerationFailure(reason: "Audio playback stopped. Please reconnect the call.") }
                return
            }
        }
        if timings.synthesisFailed, isCurrent(turnGeneration) {
            endGenerationFailure(reason: "The voice could not speak this reply. Please reconnect the call.")
        }
    }

    /// The hosted copy can stand in for a neural voice unless the user chose the
    /// device voice for this call or the hosted voice has failed in this call.
    private func hostedVoiceAvailable(for choice: CallVoiceChoice) -> Bool {
        choice.hasHostedCopy && !CallVoicePreference.shared.deviceForCall
            && hostedVoiceFailures < HostedWarmupVoice.maxFailures
    }

    /// One sentence through the hosted copy of the selected voice. Nil sends the
    /// sentence down the normal path, which waits for the on-device voice.
    private func synthesizeHosted(_ text: String, voice choice: CallVoiceChoice, generation turnGeneration: Int) async -> (samples: [Float], voiceID: String?)? {
        let speakable = VoiceTurnText.sanitizeForSpeech(text)
        guard !speakable.isEmpty, speakable.count <= HostedWarmupVoice.maxCharacters else { return nil }
        let api = self.api
        let started = Date()
        do {
            let samples = try await HostedWarmupVoice.synthesize(
                speakable, voice: choice,
                timeoutSeconds: CallVoicePreference.shared.warming == choice ? 2 : HostedWarmupVoice.timeoutSeconds
            ) { request in
                try await api.postForData(path: HostedWarmupVoice.path, body: request)
            }
            guard isCurrent(turnGeneration) else { return nil }
            guard VoiceAudioMeter.normalizedLevel(for: samples) > 0 else { throw LocalSpeechError.synthesisFailed }
            hostedVoiceFailures = 0
            hostedVoiceSentences += 1
            CallVoicePreference.shared.reportEffective(choice, hosted: true)
            Self.logger.info(
                "hosted voice sentence \(self.hostedVoiceSentences, privacy: .public) voice \(choice.rawValue, privacy: .public) chars \(speakable.count, privacy: .public) ms \(Self.milliseconds(since: started), privacy: .public)"
            )
            return (samples, HostedWarmupVoice.voiceID(for: choice))
        } catch {
            hostedVoiceFailures += 1
            Self.logger.error(
                "hosted voice failed (\(self.hostedVoiceFailures, privacy: .public)/\(HostedWarmupVoice.maxFailures, privacy: .public)): \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    /// Kokoro when it is loaded and the phone is not hot. If it cannot speak the
    /// sentence, try its hosted copy. Device speech requires an explicit choice.
    private func synthesize(_ text: String, voice choice: CallVoiceChoice, generation turnGeneration: Int) async -> (samples: [Float], voiceID: String?)? {
        guard let engines else { return nil }
        let speakable = VoiceTurnText.sanitizeForSpeech(text)
        guard !speakable.isEmpty else { return nil }

        let thermal = ProcessInfo.processInfo.thermalState
        let cool = thermal != .serious && thermal != .critical
        guard choice != .personal else { return nil }
        let neuralVoiceFailed = consecutiveNeuralFailures >= Self.maxConsecutiveNeuralFailures
        if choice.isNeural, let neural = engines.neuralVoice as? KokoroTextToSpeech, !neuralVoiceFailed, cool {
            do {
                let samples = try await neural.synthesize(speakable, voice: choice)
                guard isCurrent(turnGeneration) else { return nil }
                guard VoiceAudioMeter.normalizedLevel(for: samples) > 0 else { throw LocalSpeechError.synthesisFailed }
                consecutiveNeuralFailures = 0
                CallVoicePreference.shared.reportEffective(choice)
                return (samples, neural.modelIdentifier.map { $0 + ":" + choice.rawValue })
            } catch {
                guard isCurrent(turnGeneration) else { return nil }
                consecutiveNeuralFailures += 1
                Self.logger.error(
                    "Kokoro failed (\(self.consecutiveNeuralFailures, privacy: .public)/\(Self.maxConsecutiveNeuralFailures, privacy: .public)), local synthesis unavailable: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        guard isCurrent(turnGeneration) else { return nil }
        // The selected voice could not speak this sentence on the phone (it failed
        // to load, stopped working, or the phone is hot). Keep the same voice
        // through its hosted copy when available.
        if engines.neuralVoice != nil, hostedVoiceAvailable(for: choice),
           let clip = await synthesizeHosted(text, voice: choice, generation: turnGeneration) {
            return clip
        }
        guard isCurrent(turnGeneration) else { return nil }
        guard choice == .device else { return nil }
        CallVoicePreference.shared.reportEffective(.device)
        for attempt in 1...2 {
            guard isCurrent(turnGeneration) else { return nil }
            do {
                let samples = try await engines.systemVoice.synthesize(speakable)
                guard VoiceAudioMeter.normalizedLevel(for: samples) > 0 else { throw LocalSpeechError.synthesisFailed }
                return (samples, engines.systemVoice.modelIdentifier)
            } catch {
                Self.logger.error("system TTS attempt \(attempt, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return nil
    }

    // MARK: - Turn bookkeeping

    /// Moves what was spoken of the current reply into the transcript and history.
    private func commitAssistantMessage() {
        let spoken = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        let details = turnPromptDetails
        let voiceIDs = spokenVoiceIDs
        spokenText = ""
        turnPromptDetails = nil
        spokenVoiceIDs = []
        if speakingServiceNotice {
            speakingServiceNotice = false
            return
        }
        guard !spoken.isEmpty else { return }
        let textModelID = details?.textModelID
        let usage = textModelID != nil || !voiceIDs.isEmpty
            ? ConversationModelUsage(textModelID: textModelID, textToSpeechVoiceIDs: voiceIDs) : nil
        let message = ChatMessage(role: .assistant, text: spoken, modelUsage: usage, promptDetails: details)
        _ = finalize(message)
    }

    /// A finalized turn is recoverable before inference or transcript publication.
    private func finalize(_ message: ChatMessage) -> Bool {
        guard let conversation, (try? conversation.checkAccount()) != nil else { return false }
        do {
            var message = message
            message.voiceSequence = history.count
            try chats?.stageVoiceTurn(message, chatId: chatId)
            history.append(message)
            broadcaster.send(.transcriptUpdated(message))
            return true
        } catch {
            let endedRecorder = teardown(discardRecording: false)
            persistRecording(recorder: endedRecorder, conversation: conversation)
            broadcaster.send(.failed(message: "The transcript could not be saved on this iPhone. Check your journal key and free storage, then try again."))
            return false
        }
    }

    private func finishTurn(generation turnGeneration: Int) {
        guard isCurrent(turnGeneration) else { return }
        assistantActive = false
        isPlaybackActive = false
        broadcaster.send(.listening)
    }

    private func endForInterruption() {
        guard let conversation, audio != nil else { return }
        guard (try? conversation.checkAccount()) != nil else { invalidateAccount(); return }
        commitAssistantMessage()
        let finishedRecorder = teardown(discardRecording: false)
        broadcaster.send(.ended(reason: "The call was interrupted."))
        persistRecording(recorder: finishedRecorder, conversation: conversation)
    }

    @discardableResult
    private func teardown(discardRecording: Bool = true) -> VoiceCallRecorder? {
        generation += 1
        turnTask?.cancel()
        activeSynthesis?.cancel()
        activeSynthesis = nil
        turnTask = nil
        discardTentativeSTT()
        captureTask?.cancel()
        captureTask = nil
        audio?.onUserAudio = nil
        audio?.onAssistantAudio = nil
        audio?.onAudioLevels = nil
        audio?.stop()
        audio = nil
        let activeRecorder = recorder
        recorder = nil
        if discardRecording {
            activeRecorder?.discard()
        }
        conversation = nil
        history = []
        initialContext?.cancel()
        initialContext = nil
        voiceWarmup?.cancel()
        voiceWarmup = nil
        spokenText = ""
        turnPromptDetails = nil
        spokenVoiceIDs = []
        carriedSamples = []
        sitting = nil
        interviewItem = nil
        levelBroadcaster.send(.zero)
        pipeline = nil
        engines = nil
        assistantActive = false
        isPlaybackActive = false
        CallVoicePreference.shared.clearCall()
        return discardRecording ? nil : activeRecorder
    }

    /// Combines the recorded user and assistant tracks into one `.m4a` file,
    /// encrypts and uploads it via `MediaUploader`, seeds the local cache, and
    /// stores `recordingPath` + `recordingDurationSeconds` on the chat.
    private func persistRecording(recorder: VoiceCallRecorder?, conversation: VoiceCallConversation) {
        let chatId = conversation.chat.id
        let media = self.media
        let chats = self.chats
        Self.recordingSaves[chatId] = Task {
            defer { Self.recordingSaves[chatId] = nil }
            guard (try? conversation.checkAccount()) != nil else { recorder?.discard(); return }
            let result = await recorder?.finalize()
            if chatId.hasPrefix("live-"), let routed = chats {
                do {
                    try conversation.checkAccount()
                    try await routed.finishLiveCall(conversation.chat, recording: result)
                    if let result { try? FileManager.default.removeItem(at: result.fileURL.deletingLastPathComponent()) }
                } catch {
                    Self.logger.error("Call save interrupted. Retaining local call for recovery.")
                }
                return
            }
            guard let recording = result else { return }
            defer {
                try? FileManager.default.removeItem(at: recording.fileURL.deletingLastPathComponent())
            }
            guard let media, let chats else {
                Self.logger.warning("call recording finalized but media/chats not configured")
                return
            }
            do {
                try conversation.checkAccount()
                let item = try await media.uploadRecording(fileURL: recording.fileURL, chatId: chatId) { key in
                    try conversation.checkAccount()
                    try await chats.reserveRecordingKey(chatId: chatId, key: key)
                }
                try conversation.checkAccount()
                await media.cacheLocalOriginal(recording.fileURL, for: item.s3Key)
                try conversation.checkAccount()
                let duration = item.durationSec ?? recording.durationSeconds
                do {
                    try await chats.updateRecording(chatId: chatId, recordingPath: item.s3Key, durationSeconds: duration)
                } catch {
                    // Another device can delete the interview during the upload.
                    // Only compensate a definitive rejection. A lost acknowledgement
                    // after a successful attach must not destroy a valid recording.
                    try conversation.checkAccount()
                    if RecordingSaveError.wasDeleted(error) {
                        try await media.removeRecording(s3Key: item.s3Key)
                    }
                    throw error
                }
                Self.logger.log("saved combined call recording (\(duration, format: .fixed(precision: 1), privacy: .public)s)")
            } catch {
                Self.logger.error("failed to save combined call recording: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func resetCallState() {
        speakingServiceNotice = false
        teardown()
        history = []
        sitting = nil
        interviewItem = nil
        spokenText = ""
        turnPromptDetails = nil
        spokenVoiceIDs = []
        carriedSamples = []
        consecutiveNeuralFailures = 0
        hostedVoiceFailures = 0
        hostedVoiceSentences = 0
        lastStatusLine = ""
    }

    private static func milliseconds(since start: Date) -> Int {
        Int((Date().timeIntervalSince(start) * 1000).rounded())
    }

    /// Mutable per-turn timing shared between the request loop and playback
    /// (both run on the main actor).
    @MainActor
    private final class TurnTimings {
        let turnStart: Date
        var firstAudioMs = -1
        var synthesisFailed = false
        init(turnStart: Date) { self.turnStart = turnStart }
    }
}
