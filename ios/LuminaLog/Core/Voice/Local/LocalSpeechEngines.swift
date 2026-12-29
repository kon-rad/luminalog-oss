import AVFoundation
import FluidAudio
import Foundation
import OSLog
import os

/// Optional provenance for speech engines, stored only with encrypted dialogue.
protocol VoiceSpeechModelIdentifying: Sendable {
    var modelIdentifier: String? { get }
}

extension VoiceSpeechModelIdentifying {
    var modelIdentifier: String? { nil }
}

/// Keep the score with its own clip, including speculative recognition.
struct VoiceTranscript: Sendable {
    let text: String
    let confidence: Float?

    /// Conservative starting thresholds. Missing scores and strong speech pass.
    func isUncertainShortReply(peakSpeech: Float?) -> Bool {
        guard let peakSpeech, peakSpeech < 0.75,
              let confidence, confidence < 0.50 else { return false }
        var words = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, _, _, stop in
            words += 1
            if words > 2 { stop = true }
        }
        return (1...2).contains(words)
    }
}

/// Transcribes one finished utterance of 16 kHz mono audio, on device.
protocol VoiceSpeechToText: VoiceSpeechModelIdentifying {
    func transcribe(_ samples: [Float]) async throws -> String
    func recognize(_ samples: [Float]) async throws -> VoiceTranscript
}

extension VoiceSpeechToText {
    func recognize(_ samples: [Float]) async throws -> VoiceTranscript {
        VoiceTranscript(text: try await transcribe(samples), confidence: nil)
    }
}

/// Synthesizes one sentence to 24 kHz mono Float32 samples, on device.
protocol VoiceTextToSpeech: VoiceSpeechModelIdentifying {
    func synthesize(_ text: String) async throws -> [Float]
}

enum LocalSpeechError: LocalizedError {
    case notLoaded
    case synthesisFailed

    var errorDescription: String? {
        switch self {
        case .notLoaded: return "The on-device speech models aren't loaded yet."
        case .synthesisFailed: return "The on-device voice couldn't speak that."
        }
    }
}

// MARK: - Voice activity (Silero VAD, Core ML)

actor SileroFrameClassifier: VoiceFrameClassifying {
    private let manager: VadManager
    private var state: VadStreamState

    init(progress: ProgressHandler? = nil) async throws {
        let manager = try await VadManager(progressHandler: progress)
        self.manager = manager
        self.state = await manager.makeStreamState()
    }

    func probability(for frame: [Float]) async throws -> Float {
        let result = try await manager.processStreamingChunk(frame, state: state)
        state = result.state
        return result.probability
    }

    func reset() async {
        state = await manager.makeStreamState()
    }
}

// MARK: - Speech to text (Parakeet TDT 0.6B v3, Core ML on the Neural Engine)

actor ParakeetSpeechToText: VoiceSpeechToText {
    nonisolated var modelIdentifier: String? { "parakeet-tdt-0.6b-v3" }
    private let manager: AsrManager

    init(localDirectory: URL? = nil, progress: ProgressHandler? = nil) async throws {
        let models: AsrModels
        if let localDirectory {
            models = try AsrModels.loadLocal(from: localDirectory, version: .v3)
        } else {
            models = try await AsrModels.downloadAndLoad(version: .v3, progressHandler: progress)
        }
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.manager = manager
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await recognize(samples).text
    }

    func recognize(_ samples: [Float]) async throws -> VoiceTranscript {
        // The model rejects clips under about a second; pad a short "yes" with silence.
        var padded = samples
        let minimum = Int(VoiceAudioIO.captureSampleRate * 1.2)
        if padded.count < minimum {
            padded.append(contentsOf: [Float](repeating: 0, count: minimum - padded.count))
        }
        // A fresh decoder state per utterance: turns are independent clips.
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(padded, decoderState: &decoderState)
        return VoiceTranscript(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            confidence: result.tokenTimings?.isEmpty == false ? result.confidence : nil
        )
    }
}

// MARK: - Text to speech (Kokoro-82M, Core ML)

actor KokoroTextToSpeech: VoiceTextToSpeech {
    nonisolated var modelIdentifier: String? { "kokoro-82m" }
    private let manager: KokoroAneManager
    private var prepared: Set<CallVoiceChoice> = []
    private var preparing: [CallVoiceChoice: Task<Void, Error>] = [:]

    init() {
        // `.aneTailCpu` keeps every stage off Metal. A call must survive the screen
        // locking, and Metal work from the background gets an iPhone app killed.
        manager = KokoroAneManager(defaultVoice: CallVoiceChoice.heart.rawValue, computeUnits: .aneTailCpu, version: .legacy)
    }

    func prepareVoice(_ choice: CallVoiceChoice) async throws {
        guard choice.isNeural else { return }
        if prepared.contains(choice) { return }
        if let task = preparing[choice] {
            try await task.value
            return
        }
        let manager = self.manager
        let task = Task {
            try await manager.initialize(preloadVoices: [choice.rawValue])
        }
        preparing[choice] = task
        defer { preparing[choice] = nil }
        try await task.value
        prepared.insert(choice)
    }

    func synthesize(_ text: String) async throws -> [Float] {
        try await synthesize(text, voice: .heart)
    }

    func synthesize(_ text: String, voice: CallVoiceChoice) async throws -> [Float] {
        try await prepareVoice(voice)
        return try await render(text, voice: voice, splitsLeft: 5)
    }

    // The model limits both phonemes and predicted audio frames. Split only
    // rejected input, keeping the whole clip private until both halves succeed.
    private func render(_ text: String, voice: CallVoiceChoice, splitsLeft: Int) async throws -> [Float] {
        try Task.checkCancellation()
        do {
            let result = try await manager.synthesizeDetailed(text: text, voice: voice.rawValue)
            guard VoiceAudioMeter.normalizedLevel(for: result.samples) > 0 else {
                throw LocalSpeechError.synthesisFailed
            }
            return result.samples
        } catch let error as KokoroAneError {
            switch error {
            case .phonemeSequenceTooLong, .acousticFramesExceedCap:
                let words = text.split(whereSeparator: { $0.isWhitespace })
                guard splitsLeft > 0, words.count > 1 else { throw error }
                let middle = words.count / 2
                let left = try await render(words[..<middle].joined(separator: " "), voice: voice, splitsLeft: splitsLeft - 1)
                let right = try await render(words[middle...].joined(separator: " "), voice: voice, splitsLeft: splitsLeft - 1)
                return left + right
            default:
                throw error
            }
        }
    }

    func cleanup() async {
        prepared.removeAll()
        await manager.cleanup()
    }
}

// MARK: - Text to speech floor (Apple system voice, zero download)

/// `AVSpeechSynthesizer` rendered to buffers instead of played directly, so it
/// goes through the same player as Kokoro: echo cancellation sees it and an
/// interruption can cut it off.
///
/// Uses a dedicated `AVSpeechSynthesizer` per call with cancellation + watchdog
/// timeout protection so a barge-in or an iOS audio-session hiccup cannot wedge
/// subsequent turns behind a stalled `write` callback.
final class SystemTextToSpeech: NSObject, VoiceTextToSpeech, @unchecked Sendable {

    var modelIdentifier: String? { "apple-system:device" }

    private let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: VoiceAudioIO.playbackSampleRate, channels: 1, interleaved: false
    )!

    /// Maximum time to wait for `AVSpeechSynthesizer.write` before aborting a stalled utterance.
    private static let synthesisTimeout: TimeInterval = 8.0

    static func matchingVoice(for choice: CallVoiceChoice) -> AVSpeechSynthesisVoice? {
        let gender: AVSpeechSynthesisVoiceGender = choice.isMaleKokoro ? .male : .female
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        let preferred = language.prefix(2)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.gender == gender && !$0.voiceTraits.contains(.isPersonalVoice)
        }
        return voices.first { $0.language == language }
            ?? voices.first { $0.language.prefix(2) == preferred }
            ?? voices.first { $0.language.hasPrefix("en") }
    }

    func synthesize(_ text: String) async throws -> [Float] {
        try await synthesize(text, matching: nil)
    }

    func synthesize(_ text: String, matching choice: CallVoiceChoice?) async throws -> [Float] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LocalSpeechError.synthesisFailed }

        let utterance = AVSpeechUtterance(string: trimmed)
        if let choice, choice != .personal, choice != .device {
            guard let match = Self.matchingVoice(for: choice) else { throw LocalSpeechError.synthesisFailed }
            utterance.voice = match
        } else {
            let language = AVSpeechSynthesisVoice.currentLanguageCode()
            let installed = AVSpeechSynthesisVoice.speechVoices().filter {
                $0.language == language && !$0.voiceTraits.contains(.isPersonalVoice)
            }
            utterance.voice = installed.first { $0.quality == .premium }
                ?? installed.first { $0.quality == .enhanced }
                ?? AVSpeechSynthesisVoice(language: language)
                ?? AVSpeechSynthesisVoice(language: "en-US")
        }
        let target = self.target
        let synthesizer = AVSpeechSynthesizer()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let lock = NSLock()
                var samples: [Float] = []
                var converter: AVAudioConverter?
                var finished = false

                let watchdog = DispatchWorkItem {
                    lock.lock()
                    guard !finished else { lock.unlock(); return }
                    finished = true
                    let partial = samples
                    lock.unlock()
                    synthesizer.stopSpeaking(at: .immediate)
                    if partial.isEmpty {
                        continuation.resume(throwing: LocalSpeechError.synthesisFailed)
                    } else {
                        continuation.resume(returning: partial)
                    }
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + Self.synthesisTimeout,
                    execute: watchdog
                )

                synthesizer.write(utterance) { buffer in
                    lock.lock()
                    defer { lock.unlock() }
                    guard !finished else { return }
                    guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                        // A zero-length buffer marks the end of the utterance.
                        finished = true
                        watchdog.cancel()
                        if samples.isEmpty {
                            continuation.resume(throwing: LocalSpeechError.synthesisFailed)
                        } else {
                            continuation.resume(returning: samples)
                        }
                        return
                    }
                    if converter == nil { converter = AVAudioConverter(from: pcm.format, to: target) }
                    guard let converter else { return }
                    let capacity = AVAudioFrameCount(Double(pcm.frameLength) * target.sampleRate / pcm.format.sampleRate) + 32
                    guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
                    var consumed = false
                    var conversionError: NSError?
                    converter.convert(to: output, error: &conversionError) { _, status in
                        if consumed {
                            status.pointee = .noDataNow
                            return nil
                        }
                        consumed = true
                        status.pointee = .haveData
                        return pcm
                    }
                    if conversionError == nil, output.frameLength > 0, let channel = output.floatChannelData?[0] {
                        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
                    }
                }
            }
        } onCancel: {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}

// MARK: - Loading

/// The microphone and voice can run while Parakeet loads. Only a turn
/// with samples needs to join the load, including tentative transcription.
struct PendingRecognition: VoiceSpeechToText {
    let load: Task<ParakeetSpeechToText, Error>
    var modelIdentifier: String? { "parakeet-tdt-0.6b-v3" }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await recognize(samples).text
    }

    func recognize(_ samples: [Float]) async throws -> VoiceTranscript {
        let recognizer = try await load.value
        try Task.checkCancellation()
        return try await recognizer.recognize(samples)
    }
}

extension LocalVoiceEngineProviding {
    func prepareForCall(status: @escaping @Sendable (String) -> Void) async throws -> LocalVoiceEngineSet {
        try await prepare(status: status)
    }
}

struct LocalVoiceEngineSet: Sendable {
    let classifier: VoiceFrameClassifying
    let speechToText: VoiceSpeechToText
    /// The neural voice, or nil when this device runs the system voice only.
    let neuralVoice: VoiceTextToSpeech?
    let systemVoice: VoiceTextToSpeech
}

protocol LocalVoiceEngineProviding: Sendable {
    func prepareForCall(status: @escaping @Sendable (String) -> Void) async throws -> LocalVoiceEngineSet
    /// Downloads (first use only) and loads the models. `status` receives short
    /// user-facing progress lines. Models stay loaded between calls.
    func prepare(status: @escaping @Sendable (String) -> Void) async throws -> LocalVoiceEngineSet
    /// Fetches one curated Kokoro voice pack before it becomes the saved choice.
    func prepareVoice(_ choice: CallVoiceChoice) async throws
    /// Frees the models (memory pressure while no call is live).
    func unload() async
}

/// FluidAudio callbacks arrive on different queues. Each load has its own
/// relay so late progress from a discarded load cannot reach a new call.
final class SpeechLoadProgress: Sendable {
    typealias Handler = @Sendable (String) -> Void
    private struct State {
        var latest = "Preparing speech detection and recognition…"
        var listeners: [UUID: Handler] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func subscribe(_ handler: @escaping Handler) -> UUID {
        let id = UUID()
        state.withLock {
            $0.listeners[id] = handler
            handler($0.latest)
        }
        return id
    }

    func remove(_ id: UUID) {
        _ = state.withLock { $0.listeners.removeValue(forKey: id) }
    }

    func send(_ line: String) {
        state.withLock {
            guard line != $0.latest else { return }
            $0.latest = line
            for handler in $0.listeners.values { handler(line) }
        }
    }
}

actor LocalVoiceEngines: LocalVoiceEngineProviding {

    static let shared = LocalVoiceEngines()

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "voice-engines")

    /// Kokoro peaks near 0.9 GB of memory on a Mac. Below 6 GB of device RAM
    /// (about 5.5 GB as reported) it is not worth the jetsam risk next to the
    /// speech-to-text model, so those phones use the system voice.
    static let neuralVoiceMinimumMemory: UInt64 = 5_500_000_000

    // Cache the task as well as its result: a second call can join a cold load
    // that is still finishing after the first call was dismissed.
    private var captureLoad: Task<LocalVoiceEngineSet, Error>?
    private var kokoro = KokoroTextToSpeech()

    /// Use the same synthesizer that the capture task will hand to the call.
    func openingSynthesizer() -> KokoroTextToSpeech? {
        ProcessInfo.processInfo.physicalMemory >= Self.neuralVoiceMinimumMemory ? kokoro : nil
    }
    private var progress = SpeechLoadProgress()
    private var cachedRecognition: Task<ParakeetSpeechToText?, Never>?
    /// Start only the expensive recognizer. Silero's normal loader can
    /// download, so leave it until the call or explicit Settings action.
    func startCachedRecognition() {
        guard captureLoad == nil, cachedRecognition == nil else { return }
        cachedRecognition = Task.detached(priority: .userInitiated) {
            let directory = AsrModels.defaultCacheDirectory(for: .v3)
            guard AsrModels.modelsExist(at: directory, version: .v3),
                  !Task.isCancelled else { return nil }
            return try? await ParakeetSpeechToText(localDirectory: directory)
        }
    }

    private static func recognizeWithCache(
        _ cached: Task<ParakeetSpeechToText?, Never>?, progress: SpeechLoadProgress
    ) async throws -> ParakeetSpeechToText {
        if let ready = await cached?.value { return ready }
        try Task.checkCancellation()
        return try await ParakeetSpeechToText(progress: {
            progress.send(recognitionStatus($0))
        })
    }

    func prepareVoice(_ choice: CallVoiceChoice) async throws {
        guard choice.isNeural else { return }
        guard ProcessInfo.processInfo.physicalMemory >= Self.neuralVoiceMinimumMemory else {
            throw CallVoicePreparationError.unsupportedDevice
        }
        if choice == .personal {
            guard await PersonalCallVoice.exists else { throw PersonalCallVoice.VoiceError.locked }
            _ = try await PocketCallSpeaker.shared.prepare()
            return
        }
        try await kokoro.prepareVoice(choice)
    }

    func sample(_ choice: CallVoiceChoice) async throws -> [Float] {
        let line = "Hello. I'm here to listen."
        if choice == .device {
            guard await CallVoicePreference.shared.allowsDeviceVoice else { throw CancellationError() }
            return try await SystemTextToSpeech().synthesize(line)
        }
        try await prepareVoice(choice)
        if choice == .personal {
            guard let owner = await PersonalCallVoice.owner else { throw PersonalCallVoice.VoiceError.locked }
            return try await PocketCallSpeaker.shared.speak(line, owner: owner)
        }
        return try await kokoro.synthesize(line, voice: choice)
    }

    func prepare(status: @escaping @Sendable (String) -> Void) async throws -> LocalVoiceEngineSet {
        let engines = try await prepareForCall(status: status)
        if let pending = engines.speechToText as? PendingRecognition {
            let relay = progress
            let id = relay.subscribe(status)
            defer { relay.remove(id) }
            _ = try await pending.load.value
        }
        return engines
    }

    private var recognitionLoad: Task<ParakeetSpeechToText, Error>?

    func prepareForCall(status: @escaping @Sendable (String) -> Void) async throws -> LocalVoiceEngineSet {
        let relay = progress
        let id = relay.subscribe(status)
        defer { relay.remove(id) }
        if let captureLoad {
            return try await captureLoad.value
        }
        let voice = kokoro
        let cached = cachedRecognition
        cachedRecognition = nil
        let recognition = Task { try await Self.recognizeWithCache(cached, progress: relay) }
        recognitionLoad = recognition
        let task = Task {
            let started = Date()
            let classifier = try await SileroFrameClassifier(progress: { event in
                if case let .downloading(_, total) = event.phase, total > 0 {
                    relay.send("Downloading speech detection…")
                }
            })
            let engines = LocalVoiceEngineSet(
                classifier: classifier,
                speechToText: PendingRecognition(load: recognition),
                neuralVoice: ProcessInfo.processInfo.physicalMemory >= Self.neuralVoiceMinimumMemory ? voice : nil,
                systemVoice: SystemTextToSpeech()
            )
            try Task.checkCancellation()
            let seconds = Date().timeIntervalSince(started)
            Self.logger.log("speech detection ready in \(seconds, format: .fixed(precision: 1), privacy: .public)s")
            return engines
        }
        captureLoad = task
        Task {
            do { _ = try await recognition.value }
            catch {
                guard captureLoad == task else { return }
                captureLoad = nil
                recognitionLoad = nil
                progress = SpeechLoadProgress()
            }
        }
        do {
            return try await task.value
        } catch {
            recognition.cancel()
            if captureLoad == task {
                recognitionLoad = nil
                captureLoad = nil
                progress = SpeechLoadProgress()
            }
            throw error
        }
    }

    static func recognitionStatus(_ progress: DownloadProgress) -> String {
        // Each component resets the fraction. Report actual file counts,
        // never a fabricated overall percentage.
        switch progress.phase {
        case let .downloading(done, total) where total > 0:
            return "Downloading recognition files (\(done) of \(total))…"
        case .compiling:
            return "Compiling speech recognition on this iPhone…"
        default:
            return "Loading speech recognition into memory…"
        }
    }

    func unload() async {
        cachedRecognition?.cancel()
        cachedRecognition = nil
        progress = SpeechLoadProgress()
        recognitionLoad?.cancel()
        recognitionLoad = nil
        captureLoad?.cancel()
        captureLoad = nil
        let oldVoice = kokoro
        kokoro = KokoroTextToSpeech()
        await oldVoice.cleanup()
        await PocketCallSpeaker.shared.unload()
    }
}
