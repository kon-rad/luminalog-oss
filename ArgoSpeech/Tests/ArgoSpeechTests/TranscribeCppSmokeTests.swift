#if canImport(TranscribeCpp)
import Foundation
import Testing
@testable import ArgoSpeech

@Test func parakeetUnifiedOfflineSmoke() async throws {
    guard let modelDirectory = ProcessInfo.processInfo.environment["ARGOSPEECH_MODEL_DIRECTORY"],
          let audioPath = ProcessInfo.processInfo.environment["ARGOSPEECH_TEST_AUDIO"] else { return }
    let engine = TranscribeCppEngine(store: SpeechModelStore(directory: URL(fileURLWithPath: modelDirectory)))
    try await engine.prepare()
    let result = try await engine.transcribe(file: URL(fileURLWithPath: audioPath), context: nil)
    #expect(!result.rawText.isEmpty)
    #expect(result.rawText == result.correctedText)
    #expect(result.engineID.contains("transcribe.cpp"))
    #expect(result.modelRevision == SpeechModelManifest.parakeetUnifiedQ4.revision)
}
#endif
