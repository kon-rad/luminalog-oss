import Foundation
import Testing
@testable import ArgoSpeech

@Test func pinnedModelMetadata() {
    let manifest = SpeechModelManifest.parakeetUnifiedQ4
    #expect(manifest.byteCount == 477_274_496)
    #expect(manifest.sha256.count == 64)
    #expect(manifest.url.absoluteString.contains(manifest.revision))
    #expect(manifest.capabilities.streaming)
}

@Test func modifiedArtifactIsRejected() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let manifest = SpeechModelManifest(
        id: "fixture", revision: "1", url: URL(string: "https://example.org/model")!,
        byteCount: 3, sha256: String(repeating: "0", count: 64), license: "fixture",
        capabilities: .init(batch: true, streaming: false, contextualBiasing: false, wordTimings: false)
    )
    try Data("bad".utf8).write(to: directory.appendingPathComponent("fixture.gguf"))
    let store = SpeechModelStore(directory: directory)
    await #expect(throws: SpeechModelError.self) { try await store.installedModel(manifest) }
}
