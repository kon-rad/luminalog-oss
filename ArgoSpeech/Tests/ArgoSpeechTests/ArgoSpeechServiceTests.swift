import Foundation
import Testing
@testable import ArgoSpeech

private struct FixtureEngine: SpeechRecognitionEngine {
    let id: String
    let capabilities = SpeechEngineCapabilities(batch: true, streaming: false,
                                                contextualBiasing: false, wordTimings: false)

    func prepare() async throws {}
    func transcribe(file: URL, context: SpeechContextProfile?) async throws -> SpeechResult {
        let corrected = SpeechCorrector.correct("our go", using: context, locale: "en-US")
        return SpeechResult(rawText: "our go", correctedText: corrected.correctedText,
                            engineID: id, modelRevision: "fixture-1", corrections: corrected.corrections)
    }
    func startStream(context: SpeechContextProfile?) async throws -> any SpeechStream {
        throw ArgoSpeechServiceError.notPrepared
    }
}

@Test func switchingEnginesKeepsProfileAndHistory() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let history = try SpeechHistoryStore(directory: directory)
    let profile = SpeechContextProfile(locales: ["en-US"], terms: [
        SpeechTerm(id: "argo", canonical: "Argo", aliases: ["our go"], locale: "en-US")
    ])
    let service = try ArgoSpeechService(engines: [FixtureEngine(id: "first"), FixtureEngine(id: "second")],
                                        history: history, profile: profile)
    try await service.prepare(engine: "first")
    let first = try await service.transcribe(file: URL(fileURLWithPath: "/unused"))
    try await service.prepare(engine: "second")
    let second = try await service.transcribe(file: URL(fileURLWithPath: "/unused"))
    #expect(first.correctedText == "Argo")
    #expect(second.correctedText == "Argo")
    #expect(first.engineID == "first" && second.engineID == "second")
    #expect(try await history.records().count == 2)
    #expect(await service.profile == profile)
}

@Test func disablingHistoryWritesNothing() async throws {
    let service = try ArgoSpeechService(engines: [FixtureEngine(id: "fixture")])
    try await service.prepare(engine: "fixture")
    let result = try await service.transcribe(file: URL(fileURLWithPath: "/unused"))
    #expect(result.rawText == "our go")
}
