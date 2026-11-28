#if ARGOSPEECH_HAS_TRANSCRIBE_CPP
import AVFoundation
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
    #expect(!result.words.isEmpty)
    #expect(result.rawText == result.correctedText)
    #expect(result.engineID.contains("transcribe.cpp"))
    #expect(result.modelRevision == SpeechModelManifest.parakeetUnifiedQ4.revision)
}

@Test func parakeetUnifiedBufferedStreamSmoke() async throws {
    guard let modelDirectory = ProcessInfo.processInfo.environment["ARGOSPEECH_MODEL_DIRECTORY"],
          let audioPath = ProcessInfo.processInfo.environment["ARGOSPEECH_TEST_AUDIO"] else { return }
    let engine = TranscribeCppEngine(store: SpeechModelStore(directory: URL(fileURLWithPath: modelDirectory)))
    try await engine.prepare()
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: audioPath))
    #expect(file.processingFormat.sampleRate == 16_000)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                  frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0],
                                            count: Int(buffer.frameLength)))
    let stream = try await engine.startStream(context: nil)
    for start in stride(from: 0, to: samples.count, by: 16_000) {
        try await stream.feed(samples: Array(samples[start..<min(start + 16_000, samples.count)]),
                              sampleRate: 16_000)
    }
    try await stream.finish()
    var final: SpeechResult?
    for try await result in stream.results { final = result }
    #expect(final?.rawText.contains("fellow Americans") == true)
}
#endif
