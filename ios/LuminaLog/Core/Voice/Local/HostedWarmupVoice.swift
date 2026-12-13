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

    /// One sentence through the hosted voice, or a thrown error within `timeoutSeconds`.
    static func synthesize(
        _ text: String,
        voice: CallVoiceChoice,
        timeoutSeconds: Double = HostedWarmupVoice.timeoutSeconds,
        fetch: @escaping @Sendable (Request) async throws -> Data
    ) async throws -> [Float] {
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
