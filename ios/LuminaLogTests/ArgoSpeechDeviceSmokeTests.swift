import AVFoundation
import ArgoSpeech
import Speech
import XCTest
@testable import LuminaLog

/// Runs a synthetic spoken phrase through the device's local Apple dictation model.
/// It does not read or write a journal entry, account profile, or microphone recording.
@available(iOS 26, *)
final class ArgoSpeechDeviceSmokeTests: XCTestCase {
    func testAppleDictationTranscribesLocalSpeech() async throws {
        let file = try await synthesizeFixture()
        defer { try? FileManager.default.removeItem(at: file) }

        let engine = AppleDictationEngine(locale: Locale(identifier: "en-US"))
        let module = DictationTranscriber(locale: Locale(identifier: "en-US"), preset: .longDictation)
        let assetStatus = await AssetInventory.status(forModules: [module])
        print("ArgoSpeech device asset status before prepare: \(assetStatus)")
        try await engine.prepare()
        let result = try await engine.transcribe(file: file, context: nil)

        XCTAssertEqual(result.engineID, "apple-dictation")
        XCTAssertEqual(result.rawText, result.correctedText)
        XCTAssertGreaterThan(result.rawText.split(whereSeparator: \.isWhitespace).count, 3,
                             "Local recognition returned too little text: \(result.rawText)")
    }

    @MainActor
    func testOptInHostFilePathUsesLocalEngine() async throws {
        let file = try await synthesizeFixture()
        defer { try? FileManager.default.removeItem(at: file) }
        let flag = "argospeech.localFilePilot"
        let previous = UserDefaults.standard.object(forKey: flag)
        UserDefaults.standard.set(true, forKey: flag)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: flag) }
            else { UserDefaults.standard.removeObject(forKey: flag) }
        }

        let transcriber = ArgoSpeechFeatureTranscriber(auth: MockAuthService(signedIn: true))
        let text = try await transcriber.transcribeFile(url: file)
        XCTAssertGreaterThan(text.split(whereSeparator: { $0.isWhitespace }).count, 3,
                             "The opt-in host path returned too little text: \(text)")
    }

    private func synthesizeFixture() async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("caf")
        let synthesizer = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: "Hello Argo. This is a private local speech test.")
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")

        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var audioFile: AVAudioFile?
            var finished = false
            synthesizer.write(utterance) { buffer in
                lock.lock()
                defer { lock.unlock() }
                _ = synthesizer
                guard !finished else { return }
                guard let pcm = buffer as? AVAudioPCMBuffer else {
                    finished = true
                    continuation.resume(throwing: SpeechFixtureError.invalidBuffer)
                    return
                }
                if pcm.frameLength == 0 {
                    finished = true
                    if audioFile == nil {
                        continuation.resume(throwing: SpeechFixtureError.emptyAudio)
                    } else {
                        audioFile = nil
                        continuation.resume(returning: url)
                    }
                    return
                }
                do {
                    if audioFile == nil {
                        audioFile = try AVAudioFile(forWriting: url, settings: pcm.format.settings)
                    }
                    try audioFile?.write(from: pcm)
                } catch {
                    finished = true
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

private enum SpeechFixtureError: Error {
    case invalidBuffer
    case emptyAudio
}
