import Foundation

public struct SpeechEngineCapabilities: Codable, Sendable, Equatable {
    public var batch: Bool
    public var streaming: Bool
    public var contextualBiasing: Bool
    public var wordTimings: Bool

    public init(batch: Bool, streaming: Bool, contextualBiasing: Bool, wordTimings: Bool) {
        self.batch = batch
        self.streaming = streaming
        self.contextualBiasing = contextualBiasing
        self.wordTimings = wordTimings
    }
}

public struct SpeechSegment: Codable, Sendable, Equatable {
    public var text: String
    public var startSeconds: Double?
    public var endSeconds: Double?

    public init(text: String, startSeconds: Double? = nil, endSeconds: Double? = nil) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

public struct SpeechWord: Codable, Sendable, Equatable {
    public var text: String
    public var startSeconds: Double
    public var endSeconds: Double

    public init(text: String, startSeconds: Double, endSeconds: Double) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

public struct SpeechResult: Codable, Sendable, Equatable {
    public var rawText: String
    public var correctedText: String
    public var language: String?
    public var segments: [SpeechSegment]
    public var words: [SpeechWord]
    public var engineID: String
    public var modelRevision: String
    public var corrections: [SpeechCorrection]

    public init(rawText: String, correctedText: String, language: String? = nil,
                segments: [SpeechSegment] = [], words: [SpeechWord] = [],
                engineID: String, modelRevision: String,
                corrections: [SpeechCorrection] = []) {
        self.rawText = rawText
        self.correctedText = correctedText
        self.language = language
        self.segments = segments
        self.words = words
        self.engineID = engineID
        self.modelRevision = modelRevision
        self.corrections = corrections
    }
}

/// The host supplies audio samples, so the package never owns microphone authorization or UI.
public protocol SpeechStream: Sendable {
    var results: AsyncThrowingStream<SpeechResult, Error> { get }
    func feed(samples: [Float], sampleRate: Int) async throws
    func finish() async throws
}

public protocol SpeechRecognitionEngine: Sendable {
    var id: String { get }
    var capabilities: SpeechEngineCapabilities { get }
    func prepare() async throws
    func transcribe(file: URL, context: SpeechContextProfile?) async throws -> SpeechResult
    func startStream(context: SpeechContextProfile?) async throws -> any SpeechStream
}
