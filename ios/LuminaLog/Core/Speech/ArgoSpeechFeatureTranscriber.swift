import Foundation
import ArgoSpeech
import AVFoundation
import UIKit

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

    func startOnDeviceLiveTranscription() -> AsyncThrowingStream<String, Error> {
        legacy.startOnDeviceLiveTranscription()
    }

    func stopLiveTranscription() {
        legacy.stopLiveTranscription()
    }

    func transcribeFile(url: URL) async throws -> String {
        guard UserDefaults.standard.bool(forKey: "argospeech.localFilePilot") else {
            throw SpeechTranscriberError.unavailable
        }
        if #available(iOS 26, *) {
            guard let userID = auth.currentUserId else { throw SpeechTranscriberError.notAuthorized }
            let store = try ArgoSpeechAccountStore(accountID: userID)
            let profile = try await store.loadProfile()
            let engine = AppleDictationEngine()
            try await engine.prepare()
            let result = try await engine.transcribe(file: url, context: profile)
            guard auth.currentUserId == userID else { throw SpeechTranscriberError.notAuthorized }
            // Optional history must never turn a successful journal transcript
            // into a failed entry when local storage is unavailable.
            guard let policy = try? await store.retention() else { return result.correctedText }
            if policy.transcripts {
                var audio: Data?
                var duration: Double?
                if policy.audio {
                    let asset = AVURLAsset(url: url)
                    duration = try? await asset.load(.duration).seconds
                    audio = try? Data(contentsOf: url)
                    if duration == nil { audio = nil }
                }
                guard auth.currentUserId == userID else { throw SpeechTranscriberError.notAuthorized }
                try? await store.saveResult(result, audio: audio,
                                            audioFormat: policy.audio ? (url.pathExtension.isEmpty ? "unknown" : url.pathExtension) : nil,
                                            durationSeconds: duration,
                                            deviceID: UIDevice.current.identifierForVendor?.uuidString ?? "local-device")
            }
            return result.correctedText
        }
        throw SpeechTranscriberError.unavailable
    }
}
