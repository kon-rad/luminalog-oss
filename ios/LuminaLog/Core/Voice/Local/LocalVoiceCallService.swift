import AVFoundation
import Foundation
import OSLog
import UIKit

/// A voice call whose speech runs on the iPhone.
///
/// Microphone audio is segmented by Silero VAD, transcribed by Parakeet and the
/// reply is spoken by Kokoro (or the system voice), all on device. Only the TEXT
/// of each turn, plus the journal context the phone builds for it, goes to our
/// server (`POST /v1/ai/voice-turn`). No audio leaves the phone and the journal
/// key is never sent, so the server cannot decrypt anything during the call.
///
/// Fail closed: if the model cannot be reached the call says so and stays local.
/// There is no fallback to a cloud voice service.
@MainActor
final class LocalVoiceCallService: VoiceCallService {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "voice")

    private let api: ProxyAPIClient
    private let ai: AIService
    private let media: MediaUploader?
    private let chats: ChatRepository?
    private let engineProvider: LocalVoiceEngineProviding
    private let requestMicPermission: () async -> Bool
    private let broadcaster = VoiceCallEventBroadcaster()
    private let levelBroadcaster = VoiceAudioLevelBroadcaster()

    private static var recordingSaves: [String: Task<Void, Never>] = [:]

    static func waitForRecordingSave(chatId: String) async {
        await recordingSaves[chatId]?.value
    }

    // Per-call state.
    private var audio: VoiceAudioIO?
    private var recorder: VoiceCallRecorder?
    private var pipeline: VoiceCapturePipeline?
    private var engines: LocalVoiceEngineSet?
    private var captureTask: Task<Void, Never>?
    private var turnTask: Task<Void, Never>?
    private var chatId = ""
    private var context: VoiceCallContext?
    /// What both sides actually said and heard, in order. Sent as history.
    private var history: [ChatMessage] = []
    /// Bumped whenever the current reply is superseded (interruption, new turn,
    /// hang-up). Every await in a turn re-checks it before touching state.
    private var generation = 0
    /// True from the end of a user utterance until the reply finishes playing.
    private var assistantActive = false
    /// True once audio playback has actually started for the current turn.
    /// Prevents startup mic transients from interrupting the opening greeting
    /// before a single sample is heard.
    private var isPlaybackActive = false
    /// The part of the current reply that has started playing.
    private var spokenText = ""
    private var speakingServiceNotice = false
    /// Audio of a turn that was cut off before it was transcribed (the user kept
    /// talking). Prepended to the next utterance so nothing they said is lost.
    private var carriedSamples: [Float] = []
    /// Counts consecutive Kokoro synthesis failures; after 3 in a row, the rest
    /// of the call uses the system voice (reset to 0 on any successful sentence).
    private var consecutiveNeuralFailures = 0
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
        requestMicPermission: @escaping () async -> Bool = {
            await AVAudioApplication.requestRecordPermission()
        }
    ) {
        self.api = api
        self.ai = ai
        self.media = media
        self.chats = chats
        self.engineProvider = engineProvider
        self.requestMicPermission = requestMicPermission
        // Models stay loaded between calls so the second call connects at once.
        // Give the memory back if the system asks while no call is live.
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.audio == nil else { return }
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

    func startCall(chatId: String, journalId: String?, journalTitle: String?, interview: LifeInterviewSitting?) async throws {
        // Microphone first: a call that cannot hear the user must fail loudly (ADR-0110).
        guard await requestMicPermission() else {
            Self.logger.error("mic permission denied, refusing to start the call")
            broadcaster.send(.failed(message: VoiceCallError.microphonePermissionDenied.localizedDescription))
            throw VoiceCallError.microphonePermissionDenied
        }

        broadcaster.send(.connecting)
        resetCallState()
        self.chatId = chatId
        sitting = interview
        interviewItem = interview?.startItem
        generation += 1
        let callGeneration = generation

        if let interview {
            guard let chats else { throw ConversationHistoryError.incomplete }
            let restored = try await chats.conversationHistory(chatId: chatId, interviewId: interview.interviewId)
            guard generation == callGeneration else { return }
            history = restored
        }

        // Context and models load side by side. The context is plaintext built on
        // device (profile, today's entries, user memory, focal entry, retrieval).
        async let builtContext = try? await ai.voiceCallContext(chatId: chatId, journalId: journalId)
        let engines: LocalVoiceEngineSet
        do {
            engines = try await engineProvider.prepare { [weak self] line in
                Task { @MainActor [weak self] in
                    // Download progress repeats the same line many times a second.
                    guard let self, line != self.lastStatusLine else { return }
                    self.lastStatusLine = line
                    self.broadcaster.send(.preparing(line))
                }
            }
        } catch {
            Self.logger.error("speech models failed to load: \(error.localizedDescription, privacy: .public)")
            let message = "The on-device speech models couldn't be loaded. Check your connection for the first download, then try again."
            broadcaster.send(.failed(message: message))
            throw VoiceCallError.callConfigFailed(message)
        }
        context = await builtContext ?? nil
        // The user may have hung up while the models were loading.
        guard callGeneration == generation else { return }

        let audio = VoiceAudioIO()
        let recorder = VoiceCallRecorder(callId: chatId)
        let pipeline = VoiceCapturePipeline(
            classifier: engines.classifier,
            config: interview == nil ? .default : Self.interviewTurnConfig
        )
        await pipeline.reset()
        let microphone = audio.microphone()
        audio.onInterruption = { [weak self] in
            Task { @MainActor [weak self] in self?.endForInterruption() }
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
        if CallVoicePreference.shared.selected == .device {
            CallVoicePreference.shared.reportEffective(.device)
        } else if engines.neuralVoice == nil {
            CallVoicePreference.shared.reportEffective(.device, reason: "This iPhone is using the device voice.")
        } else {
            CallVoicePreference.shared.reportEffective(CallVoicePreference.shared.selected)
        }

        captureTask = Task { [weak self] in
            for await chunk in microphone {
                let captured = await pipeline.ingest(chunk)
                guard let self, !Task.isCancelled else { return }
                for event in captured { self.handle(event) }
            }
        }

        broadcaster.send(.connected)

        assistantActive = true
        isPlaybackActive = false
        if let openingLine = interview?.openingLine {
            // Life Story Interview uses its scripted opening line locally.
            turnTask = Task { [weak self] in
                await self?.speak(lines: [openingLine], generation: callGeneration, addToHistory: true)
            }
        } else {
            // Standard voice call: generate an engaging, context-aware opening question
            // from the LLM and stream it straight into local TTS (with static fallback).
            broadcaster.send(.assistantSpeaking(partial: nil))
            turnTask = Task { [weak self] in
                await self?.runOpeningTurn(generation: callGeneration)
            }
        }
    }

    func endCall() async {
        commitAssistantMessage()
        let finishedChatId = chatId
        let finishedRecorder = teardown(discardRecording: false)
        broadcaster.send(.ended(reason: nil))
        persistRecording(recorder: finishedRecorder, chatId: finishedChatId)
    }

    func setMuted(_ muted: Bool) {
        audio?.setMuted(muted)
        guard let pipeline else { return }
        Task { await pipeline.setMuted(muted) }
    }

    // MARK: - Capture events

    private func handle(_ event: VoiceCaptureEvent) {
        switch event {
        case .speechStarted:
            if !assistantActive { broadcaster.send(.userSpeaking) }

        case .sustainedSpeech:
            // Deliberate speech over the assistant: stop talking and listen.
            // Ignore while synthesizing the opening turn before audio starts.
            if assistantActive && isPlaybackActive { interrupt() }

        case .utterance(let samples, _):
            // Still active here means the sound was too short to interrupt
            // ("mm-hm", a cough): let the reply carry on.
            guard !assistantActive else { return }
            startTurn(samples)
        }
    }

    /// The user spoke over the reply (or over the thinking pause).
    private func interrupt() {
        Self.logger.log("barge-in, spokenChars=\(self.spokenText.count, privacy: .public)")
        generation += 1
        turnTask?.cancel()
        turnTask = nil
        audio?.stopPlayback()
        // Record what was actually heard, so the next turn's history matches reality.
        commitAssistantMessage()
        assistantActive = false
        isPlaybackActive = false
        broadcaster.send(.userSpeaking)
    }

    private func startTurn(_ samples: [Float]) {
        generation += 1
        let turnGeneration = generation
        let audioSamples = carriedSamples + samples
        carriedSamples = audioSamples
        assistantActive = true
        isPlaybackActive = false
        spokenText = ""
        broadcaster.send(.assistantSpeaking(partial: nil))
        turnTask = Task { [weak self] in
            await self?.runTurn(audioSamples, generation: turnGeneration)
        }
    }

    /// Streams a context-aware opening question when a regular voice call connects,
    /// falling back to the local greeting if the model cannot be reached.
    private func runOpeningTurn(generation turnGeneration: Int) async {
        let turnStart = Date()
        let request = VoiceTurnRequest(
            chatId: chatId,
            message: "",
            history: [],
            context: context,
            ragContext: context?.ragContext ?? "",
            now: VoiceCallClock.localNowStamp(),
            isOpening: true
        )

        let (sentences, sentenceFeed) = AsyncStream<String>.makeStream()
        let timings = TurnTimings(turnStart: turnStart)
        let playback = Task { [weak self] in
            await self?.play(sentences: sentences, generation: turnGeneration, timings: timings)
        }

        var chunker = VoiceSentenceChunker()
        var receivedAny = false
        do {
            for try await payload in api.streamEvents(path: request.endpoint, body: request) {
                guard turnGeneration == generation else { break }
                guard let data = payload.data(using: .utf8),
                      let chunk = try? JSONDecoder().decode(Delta.self, from: data),
                      let delta = chunk.delta, !delta.isEmpty else { continue }
                receivedAny = true
                for sentence in chunker.feed(delta) { sentenceFeed.yield(sentence) }
            }
            if turnGeneration == generation, let rest = chunker.flush() { sentenceFeed.yield(rest) }
        } catch {
            Self.logger.error("opening voice turn failed, using fallback greeting: \(error.localizedDescription, privacy: .public)")
        }

        if !receivedAny && turnGeneration == generation {
            sentenceFeed.yield(VoiceTurnText.firstMessage(name: context?.name ?? ""))
        }
        sentenceFeed.finish()
        await playback.value
        guard turnGeneration == generation else { return }

        commitAssistantMessage()
        finishTurn(generation: turnGeneration)
    }

    // MARK: - One turn

    private func runTurn(_ samples: [Float], generation turnGeneration: Int) async {
        guard let engines else { return }
        let turnStart = Date()

        let text = (try? await engines.speechToText.transcribe(samples)) ?? ""
        guard turnGeneration == generation else { return }
        carriedSamples = []
        let sttMs = Self.milliseconds(since: turnStart)
        guard !text.isEmpty else {
            finishTurn(generation: turnGeneration)
            return
        }

        let priorHistory = history
        let userMessage = ChatMessage(role: .user, text: text)
        guard finalize(userMessage) else { return }

        // Retrieval over past entries for THIS turn, on device (the query goes to
        // our search index as text; entries are decrypted only on the phone).
        let ragStart = Date()
        // An interview uses no journal context, so it skips the search entirely.
        let skipRetrieval = sitting != nil || VoiceTurnText.isBackchannel(text)
        let ragContext = skipRetrieval ? "" : await ai.voiceTurnContext(query: text)
        guard turnGeneration == generation else { return }
        let ragMs = Self.milliseconds(since: ragStart)

        let request = VoiceTurnRequest(
            chatId: chatId,
            message: text,
            history: priorHistory,
            context: context,
            ragContext: ragContext,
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

        var chunker = VoiceSentenceChunker()
        var receivedAny = false
        var pendingProgress: InterviewProgress?
        var terminalReason: String?
        let requestStart = Date()
        var firstTokenMs = -1
        do {
            for try await payload in api.streamEvents(path: request.endpoint, body: request) {
                guard turnGeneration == generation else { break }
                guard let data = payload.data(using: .utf8),
                      let chunk = try? JSONDecoder().decode(Delta.self, from: data) else { continue }
                if let progress = chunk.interview {
                    pendingProgress = progress
                }
                guard let delta = chunk.delta, !delta.isEmpty else { continue }
                if !receivedAny {
                    receivedAny = true
                    firstTokenMs = Self.milliseconds(since: requestStart)
                }
                for sentence in chunker.feed(delta) { sentenceFeed.yield(sentence) }
            }
            if turnGeneration == generation, let rest = chunker.flush() { sentenceFeed.yield(rest) }
        } catch {
            if case ProxyAPIError.httpError(let status, _) = error {
                if status == 413 {
                    terminalReason = "The full conversation is too long for the model. Your words are saved."
                } else if status == 404 && request.history.count > 40 {
                    terminalReason = "The server cannot process this full conversation yet. Your words are saved. Resume after the server is updated."
                }
            }
            Self.logger.error("voice turn failed: \(error.localizedDescription, privacy: .public)")
        }

        let failed = !receivedAny && turnGeneration == generation
        if failed {
            speakingServiceNotice = true
            sentenceFeed.yield(terminalReason ?? VoiceTurnText.unreachableLine)
        }
        sentenceFeed.finish()
        await playback.value
        guard turnGeneration == generation else { return }

        // Timings only, never content: this is the latency table for the device spike.
        Self.logger.log(
            "turn sttMs=\(sttMs, privacy: .public) ragMs=\(ragMs, privacy: .public) firstTokenMs=\(firstTokenMs, privacy: .public) firstAudioMs=\(timings.firstAudioMs, privacy: .public) audioSec=\(Double(samples.count) / VoiceAudioIO.captureSampleRate, format: .fixed(precision: 1), privacy: .public) failed=\(failed, privacy: .public)"
        )

        if failed {
            // This is a transport status, outside the participant dialogue.
            spokenText = ""
            speakingServiceNotice = false
            if let terminalReason {
                let id = chatId
                let savedRecording = teardown(discardRecording: false)
                broadcaster.send(.ended(reason: terminalReason))
                persistRecording(recorder: savedRecording, chatId: id)
                return
            }
        } else {
            commitAssistantMessage()
            if turnGeneration == generation, let progress = pendingProgress {
                if let item = progress.item { interviewItem = item }
                broadcaster.send(.interviewProgress(item: progress.item, sectionComplete: progress.sectionComplete))
            }
        }
        finishTurn(generation: turnGeneration)
    }

    /// Speaks fixed lines (the greeting) outside the request flow.
    private func speak(lines: [String], generation turnGeneration: Int, addToHistory: Bool) async {
        let (sentences, feed) = AsyncStream<String>.makeStream()
        lines.forEach { feed.yield($0) }
        feed.finish()
        spokenText = ""
        await play(sentences: sentences, generation: turnGeneration, timings: TurnTimings(turnStart: Date()))
        guard turnGeneration == generation else { return }
        if addToHistory { commitAssistantMessage() }
        finishTurn(generation: turnGeneration)
    }

    /// Synthesizes sentences one ahead of playback, so the gap between sentences
    /// is the audio hand-off and not the synthesis time.
    private func play(sentences: AsyncStream<String>, generation turnGeneration: Int, timings: TurnTimings) async {
        guard let audio else { return }
        // A voice change made in the sheet waits for the next reply.
        let replyVoice = CallVoicePreference.shared.selected
        let (clips, clipFeed) = AsyncStream<(text: String, samples: [Float])>.makeStream()

        let synthesis = Task { [weak self] in
            for await sentence in sentences {
                guard let self, self.generation == turnGeneration else { break }
                if let samples = await self.synthesize(sentence, voice: replyVoice) {
                    clipFeed.yield((sentence, samples))
                }
            }
            clipFeed.finish()
        }

        for await clip in clips {
            guard turnGeneration == generation else { break }
            if timings.firstAudioMs < 0 { timings.firstAudioMs = Self.milliseconds(since: timings.turnStart) }
            isPlaybackActive = true
            spokenText = spokenText.isEmpty ? clip.text : spokenText + " " + clip.text
            broadcaster.send(.assistantSpeaking(partial: spokenText))
            await audio.play(clip.samples)
        }
        synthesis.cancel()
    }

    /// Kokoro when it is loaded and the phone is not hot; otherwise the system
    /// voice. Never a cloud voice.
    private func synthesize(_ text: String, voice choice: CallVoiceChoice) async -> [Float]? {
        guard var engines else { return nil }
        let speakable = VoiceTurnText.sanitizeForSpeech(text)
        guard !speakable.isEmpty else { return nil }

        let thermal = ProcessInfo.processInfo.thermalState
        let cool = thermal != .serious && thermal != .critical
        let neuralVoiceFailed = consecutiveNeuralFailures >= Self.maxConsecutiveNeuralFailures
        // A call that began with Device voice can adopt a newly prepared
        // Kokoro voice without restarting the microphone or call.
        if choice.isNeural, engines.neuralVoice == nil, cool,
           ProcessInfo.processInfo.physicalMemory >= LocalVoiceEngines.neuralVoiceMinimumMemory,
           let refreshed = try? await engineProvider.prepare(status: { _ in }) {
            self.engines = refreshed
            engines = refreshed
        }
        if choice.isNeural, let neural = engines.neuralVoice as? KokoroTextToSpeech, !neuralVoiceFailed, cool {
            do {
                let samples = try await neural.synthesize(speakable, voice: choice)
                consecutiveNeuralFailures = 0
                CallVoicePreference.shared.reportEffective(choice)
                return samples
            } catch {
                consecutiveNeuralFailures += 1
                Self.logger.error(
                    "Kokoro failed (\(self.consecutiveNeuralFailures, privacy: .public)/\(Self.maxConsecutiveNeuralFailures, privacy: .public)), falling back to system voice for sentence: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        let reason: String?
        if !choice.isNeural { reason = nil }
        else if !cool { reason = "The phone is warm, so this call is using the device voice." }
        else if consecutiveNeuralFailures >= Self.maxConsecutiveNeuralFailures {
            reason = "The selected voice stopped working, so this call is using the device voice."
        } else {
            reason = "This iPhone is using the device voice."
        }
        CallVoicePreference.shared.reportEffective(.device, reason: reason)
        for attempt in 1...2 {
            do {
                return try await engines.systemVoice.synthesize(speakable)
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
        spokenText = ""
        if speakingServiceNotice {
            speakingServiceNotice = false
            return
        }
        guard !spoken.isEmpty else { return }
        let message = ChatMessage(role: .assistant, text: spoken)
        _ = finalize(message)
    }

    /// A finalized turn is recoverable before inference or transcript publication.
    private func finalize(_ message: ChatMessage) -> Bool {
        do {
            var message = message
            message.voiceSequence = history.count
            try chats?.stageVoiceTurn(message, chatId: chatId)
            history.append(message)
            broadcaster.send(.transcriptUpdated(message))
            return true
        } catch {
            let id = chatId
            let endedRecorder = teardown(discardRecording: false)
            persistRecording(recorder: endedRecorder, chatId: id)
            broadcaster.send(.failed(message: "The transcript could not be saved on this iPhone. Check your journal key and free storage, then try again."))
            return false
        }
    }

    private func finishTurn(generation turnGeneration: Int) {
        guard turnGeneration == generation else { return }
        assistantActive = false
        isPlaybackActive = false
        broadcaster.send(.listening)
    }

    private func endForInterruption() {
        guard audio != nil else { return }
        commitAssistantMessage()
        let finishedChatId = chatId
        let finishedRecorder = teardown(discardRecording: false)
        broadcaster.send(.ended(reason: "The call was interrupted."))
        persistRecording(recorder: finishedRecorder, chatId: finishedChatId)
    }

    @discardableResult
    private func teardown(discardRecording: Bool = true) -> VoiceCallRecorder? {
        generation += 1
        turnTask?.cancel()
        turnTask = nil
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
    private func persistRecording(recorder: VoiceCallRecorder?, chatId: String) {
        guard let recorder, !chatId.isEmpty else { return }
        let media = self.media
        let chats = self.chats
        Self.recordingSaves[chatId] = Task {
            defer { Self.recordingSaves[chatId] = nil }
            guard let recording = await recorder.finalize() else { return }
            defer {
                try? FileManager.default.removeItem(at: recording.fileURL.deletingLastPathComponent())
            }
            guard let media, let chats else {
                Self.logger.warning("call recording finalized but media/chats not configured")
                return
            }
            do {
                let item = try await media.uploadRecording(fileURL: recording.fileURL, chatId: chatId) { key in
                    try await chats.reserveRecordingKey(chatId: chatId, key: key)
                }
                await media.cacheLocalOriginal(recording.fileURL, for: item.s3Key)
                let duration = item.durationSec ?? recording.durationSeconds
                do {
                    try await chats.updateRecording(chatId: chatId, recordingPath: item.s3Key, durationSeconds: duration)
                } catch {
                    // Another device can delete the interview during the upload.
                    // Only compensate a definitive rejection. A lost acknowledgement
                    // after a successful attach must not destroy a valid recording.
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
        context = nil
        sitting = nil
        interviewItem = nil
        spokenText = ""
        carriedSamples = []
        consecutiveNeuralFailures = 0
        lastStatusLine = ""
    }

    private static func milliseconds(since start: Date) -> Int {
        Int((Date().timeIntervalSince(start) * 1000).rounded())
    }

    private struct Delta: Decodable {
        let delta: String?
        let interview: InterviewProgress?
    }

    private struct InterviewProgress: Decodable {
        let item: String?
        let sectionComplete: Bool
    }

    /// Mutable per-turn timing shared between the request loop and playback
    /// (both run on the main actor).
    @MainActor
    private final class TurnTimings {
        let turnStart: Date
        var firstAudioMs = -1
        init(turnStart: Date) { self.turnStart = turnStart }
    }
}
