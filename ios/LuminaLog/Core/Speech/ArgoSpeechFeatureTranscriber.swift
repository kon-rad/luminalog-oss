import Foundation
import ArgoSpeech

/// A narrow, opt-in file transcription path for the portable package pilot.
/// The existing live dictation path remains the host's microphone owner.
@MainActor
final class ArgoSpeechFeatureTranscriber: SpeechTranscriber {
    private let legacy = AppleSpeechTranscriber()

    var isAvailable: Bool { legacy.isAvailable }

    func requestAuthorization() async -> Bool {
        await legacy.requestAuthorization()
    }

    func startLiveTranscription() -> AsyncThrowingStream<String, Error> {
        legacy.startLiveTranscription()
    }

    func stopLiveTranscription() {
        legacy.stopLiveTranscription()
    }

    func transcribeFile(url: URL) async throws -> String {
        guard UserDefaults.standard.bool(forKey: "argospeech.localFilePilot") else {
            return try await legacy.transcribeFile(url: url)
        }
        if #available(iOS 26, *) {
            let engine = AppleDictationEngine()
            try await engine.prepare()
            let profileURL = FileManager.default.urls(for: .applicationSupportDirectory,
                                                       in: .userDomainMask)[0]
                .appendingPathComponent("ArgoSpeech/profile.json")
            let profile: SpeechContextProfile?
            if FileManager.default.fileExists(atPath: profileURL.path) {
                profile = try SpeechContextProfile.load(from: profileURL)
            } else {
                profile = nil
            }
            let result = try await engine.transcribe(file: url, context: profile)
            return result.correctedText
        }
        throw SpeechTranscriberError.unavailable
    }
}
