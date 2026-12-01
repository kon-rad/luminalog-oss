import Foundation

public enum ArgoSpeechServiceError: Error, Sendable {
    case unknownEngine(String)
    case notPrepared
}

/// Engine selection does not touch the portable profile or local history.
public actor ArgoSpeechService {
    private let engines: [String: any SpeechRecognitionEngine]
    private let history: SpeechHistoryStore?
    private let deviceID: String
    private var selectedEngine: (any SpeechRecognitionEngine)?
    public private(set) var profile: SpeechContextProfile?
    /// A failed optional history write never discards an otherwise valid transcript.
    public private(set) var lastHistoryError: String?

    public init(engines: [any SpeechRecognitionEngine], history: SpeechHistoryStore? = nil,
                deviceID: String = UUID().uuidString, profile: SpeechContextProfile? = nil) throws {
        try profile?.validate()
        self.engines = Dictionary(uniqueKeysWithValues: engines.map { ($0.id, $0) })
        self.history = history
        self.deviceID = deviceID
        self.profile = profile
    }

    public func prepare(engine id: String) async throws {
        guard let engine = engines[id] else { throw ArgoSpeechServiceError.unknownEngine(id) }
        try await engine.prepare()
        selectedEngine = engine
    }

    public func transcribe(file: URL, context: SpeechContextProfile? = nil) async throws -> SpeechResult {
        guard let selectedEngine else { throw ArgoSpeechServiceError.notPrepared }
        let result = try await selectedEngine.transcribe(file: file, context: context ?? profile)
        lastHistoryError = nil
        if let history {
            do {
                try await history.save(SpeechHistoryRecord(
                deviceID: deviceID, rawText: result.rawText, correctedText: result.correctedText,
                engine: result.engineID, modelRevision: result.modelRevision,
                corrections: result.corrections.map {
                    SpeechStoredCorrection(raw: $0.rawSpan, replacement: $0.replacement,
                                           ruleID: $0.ruleID, reason: $0.reason)
                }
                ))
            } catch {
                lastHistoryError = String(describing: error)
            }
        }
        return result
    }

    public func startStream(context: SpeechContextProfile? = nil) async throws -> any SpeechStream {
        guard let selectedEngine else { throw ArgoSpeechServiceError.notPrepared }
        return try await selectedEngine.startStream(context: context ?? profile)
    }

    public func importProfile(from url: URL) throws {
        profile = try SpeechContextProfile.load(from: url)
    }

    public func exportProfile(to url: URL) throws {
        guard let profile else { throw SpeechProfileError.unsupportedFormat }
        try profile.write(to: url)
    }

    public func exportArchive(to url: URL, contents: SpeechArchiveContents, key: Data) async throws {
        guard let profile else { throw SpeechProfileError.unsupportedFormat }
        guard let history else { throw ArgoSpeechServiceError.notPrepared }
        try await SpeechArchive.export(profile: profile, history: history,
                                       contents: contents, to: url, key: key)
    }

    public func importArchive(from url: URL, key: Data) async throws {
        guard let history else { throw ArgoSpeechServiceError.notPrepared }
        profile = try await SpeechArchive.import(from: url, into: history, key: key)
    }
}
