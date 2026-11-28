import Foundation
import ArgoSpeech
import CryptoKit

/// A narrow, opt-in file transcription path for the portable package pilot.
/// The existing live dictation path remains the host's microphone owner.
@MainActor
final class ArgoSpeechFeatureTranscriber: SpeechTranscriber {
    private let legacy = AppleSpeechTranscriber()
    private let auth: AuthService

    init(auth: AuthService) {
        self.auth = auth
    }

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
            guard let userID = auth.currentUserId else { throw SpeechTranscriberError.notAuthorized }
            // Keep terminology separate for every signed-in account. The hash
            // avoids using a raw account identifier as a filesystem component.
            let accountFolder = SHA256.hash(data: Data(userID.utf8))
                .map { String(format: "%02x", $0) }.joined()
            let profileURL = FileManager.default.urls(for: .applicationSupportDirectory,
                                                       in: .userDomainMask)[0]
                .appendingPathComponent("ArgoSpeech/Profiles/")
                .appendingPathComponent(accountFolder)
                .appendingPathComponent("profile.json")
            let profile = FileManager.default.fileExists(atPath: profileURL.path)
                ? try SpeechContextProfile.load(from: profileURL) : nil
            let engine = AppleDictationEngine()
            try await engine.prepare()
            let result = try await engine.transcribe(file: url, context: profile)
            guard auth.currentUserId == userID else { throw SpeechTranscriberError.notAuthorized }
            return result.correctedText
        }
        throw SpeechTranscriberError.unavailable
    }
}
