import CoreML
import CryptoKit
import FluidAudio
import Foundation

/// Only encrypted conditioning data persists. No voice samples or profile identifiers in requests.
@MainActor
enum PersonalCallVoice {
    static weak var services: AppServices?

    static func removeInterruptedRecordings() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: URL.temporaryDirectory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent.hasPrefix("argo-enroll-") && file.pathExtension == "wav" {
            try? FileManager.default.removeItem(at: file)
        }
    }
    static var owner: String? {
        guard let services, let id = services.auth.currentUserId, !id.isEmpty,
              services.keys.ownerID == id, services.keys.currentDataKey != nil else { return nil }
        return id
    }

    private static func identifier(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static var selectionKey: String? { owner.map { "personalVoice.selected." + identifier($0) } }

    private static func url(_ id: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "PersonalCallVoices")
            .appending(path: identifier(id) + ".voice")
    }

    static var exists: Bool {
        guard let owner else { return false }
        return FileManager.default.fileExists(atPath: url(owner).path)
    }

    private static func key(_ id: String) throws -> SymmetricKey {
        guard owner == id, let secret = services?.keys.currentDataKey else { throw VoiceError.locked }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data(id.utf8),
                                      info: Data("argo.pocket.english.v1".utf8), outputByteCount: 32)
    }

    static func save(_ voice: PocketTtsVoiceData, for id: String) throws {
        let data = voice.audioPrompt.withUnsafeBytes { Data($0) }
        guard voice.promptLength > 0, voice.promptLength <= 125,
              data.count == voice.promptLength * 1024 * 4,
              let sealed = try AES.GCM.seal(data, using: key(id)).combined else { throw VoiceError.invalid }
        let file = url(id)
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        try sealed.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func load(for id: String) throws -> PocketTtsVoiceData {
        let secret = try key(id)
        let data: Data
        do {
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url(id)))
            data = try AES.GCM.open(box, using: secret)
        } catch {
            throw VoiceError.unreadable
        }
        guard !data.isEmpty, data.count % 4096 == 0, data.count <= 125 * 4096 else { throw VoiceError.unreadable }
        var values = [Float](repeating: 0, count: data.count / 4)
        _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return PocketTtsVoiceData(audioPrompt: values, promptLength: data.count / 4096)
    }

    static func delete(for id: String) throws {
        let file = url(id)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        UserDefaults.standard.removeObject(forKey: "personalVoice.selected." + identifier(id))
    }

    enum VoiceError: LocalizedError {
        case locked, invalid, unreadable, cooling, synthesis
        var errorDescription: String? {
            switch self {
            case .locked: return "Unlock your journal to use My Voice."
            case .unreadable: return "Couldn’t open your saved voice. Check your account and unlock your journal, then retry."
            case .cooling: return "Let your device cool down before retrying My Voice."
            case .synthesis: return "The speech engine couldn’t play My Voice. Retry to reload it."
            case .invalid: return "Couldn’t prepare My Voice. Record again in a quiet place."
            }
        }
    }
}

actor PocketCallSpeaker {
    static let shared = PocketCallSpeaker()
    private var loading: Task<PocketTtsManager, Error>?

    private var useOriginal = false

    // A manager can initialize successfully and fail only at first inference.
    // Retry on a fresh graph, keeping the same encrypted voice and owner.
    func resetAfterFailure() {
        unload()
        useOriginal.toggle()
    }

    func prepare() async throws -> PocketTtsManager {
        if let loading { return try await loading.value }
        let originalFirst = useOriginal
        let task = Task {
            // Avoid Metal when an active call continues behind the lock screen.
            let units = PocketTtsComputeUnits(
                conditioner: .cpuAndNeuralEngine, flowLM: .cpuAndNeuralEngine,
                flowDecoder: .cpuAndNeuralEngine, mimiDecoder: .cpuOnly, mimiEncoder: .cpuOnly)
            // The default rank-five graph targets the GPU. Use the ANE-compatible
            // graph on iPhone, retaining the original pack for offline upgrades.
            let preferred = originalFirst ? PocketTtsManager(computeUnits: units)
                : PocketTtsManager(placement: .ane, computeUnits: units)
            do {
                try await preferred.initialize()
                try Task.checkCancellation()
                return preferred
            } catch {
                try Task.checkCancellation()
                let alternate = originalFirst ? PocketTtsManager(placement: .ane, computeUnits: units)
                    : PocketTtsManager(computeUnits: units)
                try await alternate.initialize()
                try Task.checkCancellation()
                return alternate
            }
        }
        loading = task
        do { return try await task.value }
        catch {
            if !task.isCancelled { loading = nil }
            throw error
        }
    }

    func unload() {
        loading?.cancel()
        loading = nil
    }

    func enroll(_ url: URL) async throws -> PocketTtsVoiceData {
        let manager = try await prepare()
        try Task.checkCancellation()
        return try await manager.cloneVoice(from: url)
    }

    func callFrames(_ text: String, owner: String) async throws
        -> AsyncThrowingStream<PocketTtsSynthesizer.AudioFrame, Error> {
        let voice = try await PersonalCallVoice.load(for: owner)
        let manager = try await prepare()
        guard await PersonalCallVoice.owner == owner else { throw CancellationError() }
        try Task.checkCancellation()
        return try await manager.synthesizeStreaming(text: text, voiceData: voice)
    }

    func render(_ text: String, voice: PocketTtsVoiceData) async throws -> [Float] {
        let manager = try await prepare()
        try Task.checkCancellation()
        let frames = try await manager.synthesizeStreaming(text: text, voiceData: voice)
        var samples: [Float] = []
        for try await frame in frames {
            try Task.checkCancellation()
            samples.append(contentsOf: frame.samples)
        }
        guard VoiceAudioMeter.normalizedLevel(for: samples) > 0 else { throw LocalSpeechError.synthesisFailed }
        return samples
    }

    func speak(_ text: String, owner: String) async throws -> [Float] {
        let voice = try await PersonalCallVoice.load(for: owner)
        let samples: [Float]
        do {
            samples = try await render(text, voice: voice)
        } catch {
            try Task.checkCancellation()
            guard await PersonalCallVoice.owner == owner else { throw CancellationError() }
            resetAfterFailure()
            samples = try await render(text, voice: voice)
        }
        guard await PersonalCallVoice.owner == owner else { throw CancellationError() }
        return samples
    }
}
