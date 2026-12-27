import Foundation

/// The hosted copy of the on-device voice, used only while the on-device
/// model is still loading at the start of a call.
///
/// The server forwards one reply sentence to hosted Kokoro with the same voice
/// id the phone uses, and returns raw audio. Only the assistant's reply text
/// leaves the phone, and it came from the server one step earlier.
enum HostedWarmupVoice {

    static let path = "/v1/ai/voice-speech"
    /// The server rejects longer text; such a sentence waits for the on-device voice.
    static let maxCharacters = 600
    /// A slow sentence is dead air. Past this the call waits for the on-device voice.
    static let timeoutSeconds: Double = 6
    /// After this many failures in one call the hosted voice is not tried again.
    static let maxFailures = 2

    struct Request: Encodable, Equatable {
        let text: String
        let voice: String
    }

    enum Failure: Error {
        case localOnly
        case empty
        case timedOut
    }

    /// Recorded with the message, so a transcript shows which voice spoke.
    static func voiceID(for choice: CallVoiceChoice) -> String {
        "venice-kokoro:" + choice.rawValue
    }

    /// Signed 16-bit little-endian mono PCM at the playback rate, as floats in -1...1.
    static func samples(fromPCM16 data: Data) -> [Float] {
        let count = data.count / 2
        guard count > 0 else { return [] }
        return data.withUnsafeBytes { raw in
            (0..<count).map { index in
                let low = UInt16(raw[index * 2])
                let high = UInt16(raw[index * 2 + 1])
                return Float(Int16(bitPattern: high << 8 | low)) / 32_768
            }
        }
    }

    /// Release the caller immediately on local readiness, even if cancellation
    /// of an in-flight authentication or network operation takes longer.
    @MainActor
    static func whileLoading(
        localReady: @escaping @MainActor () async -> Void,
        fetch: @escaping @MainActor () async throws -> [Float]
    ) async -> [Float]? {
        let (results, output) = AsyncStream<[Float]?>.makeStream()
        let local = Task { await localReady(); output.yield(nil) }
        let remote = Task {
            guard !Task.isCancelled else { return }
            let samples = try? await fetch()
            output.yield(samples)
        }
        defer {
            local.cancel()
            remote.cancel()
            output.finish()
        }
        for await result in results { return result }
        return nil
    }

    /// One sentence through the hosted voice, or a thrown error within `timeoutSeconds`.
    static func synthesize(
        _ text: String,
        voice: CallVoiceChoice,
        timeoutSeconds: Double = HostedWarmupVoice.timeoutSeconds,
        fetch: @escaping @Sendable (Request) async throws -> Data
    ) async throws -> [Float] {
        guard voice.hasHostedCopy else { throw Failure.localOnly }
        let request = Request(text: text, voice: voice.rawValue)
        let data = try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { try await fetch(request) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw Failure.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw Failure.empty }
            return first
        }
        let samples = samples(fromPCM16: data)
        guard !samples.isEmpty else { throw Failure.empty }
        return samples
    }
}

/// Hosted speech recognition for the same loading window: one finished
/// utterance is uploaded and transcribed by the server until the on-device
/// recognizer is in memory. Speech detection always stays on the phone.
enum HostedWarmupSpeech {

    static let path = "/v1/ai/transcribe-clip"
    static let modelID = "venice-whisper-large-v3"
    static let timeoutSeconds: Double = 10
    static let maxFailures = 2

    struct Response: Decodable {
        let text: String
    }

    /// 16-bit mono WAV for float samples in -1...1.
    static func wav(from samples: [Float], sampleRate: Int) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append32(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append32(16)
        append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2))
        append16(2); append16(16)
        data.append(contentsOf: Array("data".utf8)); append32(bytes)
        for sample in samples {
            // A non-finite sample would trap in the integer conversion.
            let clamped = sample.isFinite ? max(-1, min(1, sample)) : 0
            append16(UInt16(bitPattern: Int16(clamped * 32_767)))
        }
        return data
    }

    static func transcribe(
        _ samples: [Float],
        sampleRate: Int,
        timeoutSeconds: Double = HostedWarmupSpeech.timeoutSeconds,
        upload: @escaping @Sendable (Data) async throws -> Response
    ) async throws -> String {
        let audio = wav(from: samples, sampleRate: sampleRate)
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await upload(audio).text.trimmingCharacters(in: .whitespacesAndNewlines) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw HostedWarmupVoice.Failure.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw HostedWarmupVoice.Failure.empty }
            return first
        }
    }
}

/// Speech recognition for a call that can start before the on-device model is
/// loaded. Until the model is ready an utterance goes to the hosted recognizer,
/// if one was provided; afterwards everything is transcribed on the phone.
final class WarmupSpeechToText: VoiceSpeechToText, @unchecked Sendable {

    typealias Remote = @Sendable ([Float]) async throws -> String

    private let local: Task<any VoiceSpeechToText, Error>
    private let lock = NSLock()
    private var ready: (any VoiceSpeechToText)?
    private var remote: Remote?
    private var remoteFailures = 0
    private var lastWasHosted = false
    private let onSource: @Sendable (_ hosted: Bool) -> Void

    init(local: Task<any VoiceSpeechToText, Error>, onSource: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.local = local
        self.onSource = onSource
        Task { [weak self] in
            guard let engine = try? await local.value else { return }
            self?.locked { $0.ready = engine }
        }
    }

    var modelIdentifier: String? {
        locked { $0.lastWasHosted ? HostedWarmupSpeech.modelID : ($0.ready?.modelIdentifier ?? "parakeet-tdt-0.6b-v3") }
    }

    var isLocalReady: Bool { locked { $0.ready != nil } }

    /// Returns once the on-device recognizer has finished loading or failed.
    func localSettled() async {
        _ = try? await local.value
    }

    /// The hosted recognizer for this call, or nil to always wait for the phone.
    func setRemote(_ remote: Remote?) {
        locked { $0.remote = remote; $0.remoteFailures = 0 }
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await recognize(samples).text
    }

    func recognize(_ samples: [Float]) async throws -> VoiceTranscript {
        if let engine = locked({ $0.ready }) {
            return try await finish(hosted: false) { try await engine.recognize(samples) }
        }
        if let remote = locked({ $0.remoteFailures < HostedWarmupSpeech.maxFailures ? $0.remote : nil }) {
            do {
                let text = try await remote(samples)
                locked { $0.remoteFailures = 0 }
                return try await finish(hosted: true) { VoiceTranscript(text: text, confidence: nil) }
            } catch {
                locked { $0.remoteFailures += 1 }
            }
        }
        let engine = try await local.value
        return try await finish(hosted: false) { try await engine.recognize(samples) }
    }

    private func finish(hosted: Bool, _ work: () async throws -> VoiceTranscript) async throws -> VoiceTranscript {
        let result = try await work()
        locked { $0.lastWasHosted = hosted }
        onSource(hosted)
        return result
    }

    private func locked<T>(_ body: (WarmupSpeechToText) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(self)
    }
}
