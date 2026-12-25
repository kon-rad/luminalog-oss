import Foundation
import ArgoSpeech
import AVFoundation
import UIKit

/// A narrow, opt-in file transcription path for the portable package pilot.
/// The existing live dictation path remains the host's microphone owner.
@MainActor
final class ArgoSpeechFeatureTranscriber: SpeechTranscriber {
    private let legacy = AppleSpeechTranscriber()
    private let auth: AuthService
    private static let maxFileChunkSeconds: Double = 120

    init(auth: AuthService) {
        self.auth = auth
    }

    #if DEBUG
    private static func diagnosticSignal(_ url: URL) -> String {
        guard let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384) else { return "unreadable" }
        var energy = 0.0
        var samples = 0
        while file.framePosition < file.length {
            do { try file.read(into: buffer) } catch { return "unreadable" }
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            let n = Int(buffer.frameLength)
            for i in 0..<n { let x = Double(channels[0][i]); energy += x * x }
            samples += n
        }
        guard samples > 0 else { return "empty" }
        let rms = sqrt(energy / Double(samples))
        if rms < 0.0001 { return "silent" }
        if rms < 0.003 { return "quiet" }
        return "audible"
    }
    #endif

    var isAvailable: Bool { legacy.isAvailable }

    func requestAuthorization() async -> Bool {
        await legacy.requestAuthorization()
    }

    func startLiveTranscription() -> AsyncThrowingStream<String, Error> {
        legacy.startLiveTranscription()
    }

    func startOnDeviceLiveTranscription() -> AsyncThrowingStream<String, Error> {
        legacy.startOnDeviceLiveTranscription()
    }

    func stopLiveTranscription() {
        legacy.stopLiveTranscription()
    }

    func transcribeFile(url: URL) async throws -> String {
        guard UserDefaults.standard.bool(forKey: "argospeech.localFilePilot") else {
            throw SpeechTranscriberError.unavailable
        }
        if #available(iOS 26, visionOS 26, *) {
            guard let userID = auth.currentUserId else { throw SpeechTranscriberError.notAuthorized }
            let store = try ArgoSpeechAccountStore(accountID: userID)
            let profile = try await store.loadProfile()
            let engine = AppleDictationEngine()
            try await engine.prepare()
            // Bound each recognition session so long recordings do not depend on
            // one analyzer completing a 12–20 minute file in a single pass.
            let chunks = try await AudioTranscriptionPreparer().prepareChunks(
                from: url, maxChunkSeconds: Self.maxFileChunkSeconds)
            defer { chunks.forEach { try? FileManager.default.removeItem(at: $0) } }
            var results: [SpeechResult] = []
            for (index, chunk) in chunks.enumerated() {
                guard auth.currentUserId == userID else { throw SpeechTranscriberError.notAuthorized }
                let part = try await engine.transcribe(file: chunk, context: profile)
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-diagnose-recent-transcripts") { print("JOURNAL_DIAG chunk=\(index + 1)/\(chunks.count) words=\(WordCount.of(part.correctedText)) signal=\(Self.diagnosticSignal(chunk))") }
                #endif
                results.append(part)
            }
            guard let first = results.first else { throw SpeechTranscriberError.recognitionFailed }
            let result = SpeechResult(
                rawText: results.map(\.rawText).filter { !$0.isEmpty }.joined(separator: " "),
                correctedText: results.map(\.correctedText).filter { !$0.isEmpty }.joined(separator: " "),
                language: first.language,
                segments: results.enumerated().flatMap { index, part in
                    part.segments.map { segment in
                        let offset = Double(index) * Self.maxFileChunkSeconds
                        return SpeechSegment(text: segment.text,
                            startSeconds: segment.startSeconds.map { $0 + offset },
                            endSeconds: segment.endSeconds.map { $0 + offset })
                    }
                },
                words: results.enumerated().flatMap { index, part in
                    part.words.map { word in
                        let offset = Double(index) * Self.maxFileChunkSeconds
                        return SpeechWord(text: word.text, startSeconds: word.startSeconds + offset,
                                          endSeconds: word.endSeconds + offset)
                    }
                },
                engineID: first.engineID, modelRevision: first.modelRevision,
                corrections: results.flatMap(\.corrections))
            guard auth.currentUserId == userID else { throw SpeechTranscriberError.notAuthorized }
            // Optional history must never turn a successful journal transcript
            // into a failed entry when local storage is unavailable.
            guard let policy = try? await store.retention() else { return result.correctedText }
            if policy.transcripts {
                var audio: Data?
                var duration: Double?
                if policy.audio {
                    let asset = AVURLAsset(url: url)
                    duration = try? await asset.load(.duration).seconds
                    audio = try? Data(contentsOf: url)
                    if duration == nil { audio = nil }
                }
                guard auth.currentUserId == userID else { throw SpeechTranscriberError.notAuthorized }
                try? await store.saveResult(result, audio: audio,
                                            audioFormat: policy.audio ? (url.pathExtension.isEmpty ? "unknown" : url.pathExtension) : nil,
                                            durationSeconds: duration,
                                            deviceID: UIDevice.current.identifierForVendor?.uuidString ?? "local-device")
            }
            return result.correctedText
        }
        throw SpeechTranscriberError.unavailable
    }
}
