#if canImport(TranscribeCpp)
import AVFoundation
import Foundation
import TranscribeCpp

public enum TranscribeCppEngineError: Error {
    case notPrepared
    case invalidAudio
    case streamingUnsupported
}

/// An opt-in binding over transcribe.cpp. The native XCFramework is supplied
/// by the upstream Swift package; no native binary is copied into ArgoSpeech.
public actor TranscribeCppEngine: SpeechRecognitionEngine {
    public nonisolated let id = "transcribe.cpp/parakeet-unified-en-0.6b"
    public nonisolated let capabilities = SpeechEngineCapabilities(
        batch: true, streaming: false, contextualBiasing: false, wordTimings: true
    )

    private let store: SpeechModelStore
    private var model: Model?

    public init(store: SpeechModelStore) {
        self.store = store
    }

    public func prepare() async throws {
        if model != nil { return }
        let path = try await store.install(.parakeetUnifiedQ4)
        model = try Model(path: path.path)
    }

    public func transcribe(file: URL, context: SpeechContextProfile?) async throws -> SpeechResult {
        guard let model else { throw TranscribeCppEngineError.notPrepared }
        let pcm = try Self.loadAudio(file)
        let transcript = try await model.session().run(pcm)
        let locale = context?.locales.first ?? "en-US"
        let corrected = SpeechCorrector.correct(transcript.text, using: context, locale: locale)
        let segments = transcript.segments.map {
            SpeechSegment(text: $0.text, startSeconds: Double($0.t0Ms) / 1000,
                          endSeconds: Double($0.t1Ms) / 1000)
        }
        return SpeechResult(rawText: transcript.text, correctedText: corrected.correctedText,
                            language: transcript.language, segments: segments,
                            engineID: id, modelRevision: SpeechModelManifest.parakeetUnifiedQ4.revision,
                            corrections: corrected.corrections)
    }

    public func startStream(context: SpeechContextProfile?) async throws -> any SpeechStream {
        throw TranscribeCppEngineError.streamingUnsupported
    }

    private static func loadAudio(_ url: URL) throws -> [Float] {
        let input = try AVAudioFile(forReading: url)
        guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: 16_000, channels: 1,
                                                interleaved: false),
              let converter = AVAudioConverter(from: input.processingFormat, to: outputFormat)
        else { throw TranscribeCppEngineError.invalidAudio }
        let frameCount = AVAudioFrameCount(input.length)
        guard frameCount > 0,
              let source = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: frameCount)
        else { throw TranscribeCppEngineError.invalidAudio }
        try input.read(into: source)
        let capacity = AVAudioFrameCount(ceil(Double(source.frameLength) * 16_000 /
                                              input.processingFormat.sampleRate)) + 1024
        guard let destination = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        else { throw TranscribeCppEngineError.invalidAudio }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: destination, error: &conversionError) { _, state in
            if supplied {
                state.pointee = .endOfStream
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return source
        }
        guard conversionError == nil, status != .error,
              let channel = destination.floatChannelData?[0], destination.frameLength > 0
        else { throw conversionError ?? TranscribeCppEngineError.invalidAudio }
        return Array(UnsafeBufferPointer(start: channel, count: Int(destination.frameLength)))
    }
}
#endif
