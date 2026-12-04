import AVFoundation
import FluidAudio
import Foundation
import OSLog

/// Optional provenance for speech engines, stored only with encrypted dialogue.
protocol VoiceSpeechModelIdentifying: Sendable {
    var modelIdentifier: String? { get }
}

extension VoiceSpeechModelIdentifying {
    var modelIdentifier: String? { nil }
}

/// Transcribes one finished utterance of 16 kHz mono audio, on device.
protocol VoiceSpeechToText: VoiceSpeechModelIdentifying {
    func transcribe(_ samples: [Float]) async throws -> String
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

    init(progress: ProgressHandler? = nil) async throws {
        let models = try await AsrModels.downloadAndLoad(version: .v3, progressHandler: progress)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.manager = manager
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        // The model rejects clips under about a second; pad a short "yes" with silence.
        var padded = samples
        let minimum = Int(VoiceAudioIO.captureSampleRate * 1.2)
        if padded.count < minimum {
            padded.append(contentsOf: [Float](repeating: 0, count: minimum - padded.count))
        }
        // A fresh decoder state per utterance: turns are independent clips.
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(padded, decoderState: &decoderState)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let result = try await manager.synthesizeDetailed(text: text, voice: voice.rawValue)
        guard !result.samples.isEmpty else { throw LocalSpeechError.synthesisFailed }
        return result.samples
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

    func synthesize(_ text: String) async throws -> [Float] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LocalSpeechError.synthesisFailed }

        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
            ?? AVSpeechSynthesisVoice(language: "en-US")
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

/// The loaded on-device models for a call.
struct LocalVoiceEngineSet: Sendable {
    let classifier: VoiceFrameClassifying
    let speechToText: VoiceSpeechToText
    /// The neural voice, or nil when this device runs the system voice only.
    let neuralVoice: VoiceTextToSpeech?
    let systemVoice: VoiceTextToSpeech
}

protocol LocalVoiceEngineProviding: Sendable {
    /// Downloads (first use only) and loads the models. `status` receives short
    /// user-facing progress lines. Models stay loaded between calls.
    func prepare(status: @escaping @Sendable (String) -> Void) async throws -> LocalVoiceEngineSet
    /// Fetches one curated Kokoro voice pack before it becomes the saved choice.
    func prepareVoice(_ choice: CallVoiceChoice) async throws
    /// Frees the models (memory pressure while no call is live).
    func unload() async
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

    func prepareVoice(_ choice: CallVoiceChoice) async throws {
        guard choice.isNeural else { return }
        guard ProcessInfo.processInfo.physicalMemory >= Self.neuralVoiceMinimumMemory else {
            throw CallVoicePreparationError.unsupportedDevice
        }
        try await kokoro.prepareVoice(choice)
    }

    func sample(_ choice: CallVoiceChoice) async throws -> [Float] {
        let line = "Hello. I'm here to listen."
        if choice == .device { return try await SystemTextToSpeech().synthesize(line) }
        try await prepareVoice(choice)
        return try await kokoro.synthesize(line, voice: choice)
    }

    func prepare(status: @escaping @Sendable (String) -> Void) async throws -> LocalVoiceEngineSet {
        if let captureLoad {
            return try await captureLoad.value
        }
        status(Self.loadingSpeech)
        let voice = kokoro
        let task = Task {
            let started = Date()
            async let classifier = SileroFrameClassifier()
            async let recognition = ParakeetSpeechToText(progress: { progress in
                status(Self.recognitionStatus(progress))
            })
            // Playback prepares Kokoro while waiting for the opening reply.
            // Microphone readiness depends only on detection and recognition.
            let engines = try await LocalVoiceEngineSet(
                classifier: classifier,
                speechToText: recognition,
                neuralVoice: ProcessInfo.processInfo.physicalMemory >= Self.neuralVoiceMinimumMemory ? voice : nil,
                systemVoice: SystemTextToSpeech()
            )
            let seconds = Date().timeIntervalSince(started)
            Self.logger.log("capture models ready in \(seconds, format: .fixed(precision: 1), privacy: .public)s")
            return engines
        }
        captureLoad = task
        do {
            return try await task.value
        } catch {
            if captureLoad == task { captureLoad = nil }
            throw error
        }
    }

    private static let loadingSpeech = "Loading on-device speech into memory…"

    static func recognitionStatus(_ progress: DownloadProgress) -> String {
        // FluidAudio reports cached files as a download event with zero files.
        // Its fractions also cover compilation and restart for each component.
        if case let .downloading(_, totalFiles) = progress.phase, totalFiles > 0 {
            return "Downloading speech files for this iPhone…"
        }
        return loadingSpeech
    }

    func unload() async {
        captureLoad?.cancel()
        captureLoad = nil
        let oldVoice = kokoro
        kokoro = KokoroTextToSpeech()
        await oldVoice.cleanup()
    }
}
