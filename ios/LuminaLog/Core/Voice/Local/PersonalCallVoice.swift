import CoreML
import CryptoKit
import FluidAudio
import Foundation
import OSLog

/// Only encrypted conditioning data persists. Hosted use requires separate consent.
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

    static var hostedConsentKey: String? {
        owner.map { "personalVoice.server.v1." + identifier($0) }
    }

    static var hosted: Bool {
        guard exists, let key = hostedConsentKey else { return false }
        return UserDefaults.standard.bool(forKey: key)
    }

    static func setHosted(_ value: Bool) {
        guard let key = hostedConsentKey else { return }
        UserDefaults.standard.set(value && exists, forKey: key)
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
        setHosted(false)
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
        UserDefaults.standard.removeObject(forKey: "personalVoice.server.v1." + identifier(id))
        UserDefaults.standard.removeObject(forKey: "personalVoice.selected." + identifier(id))
    }

    enum VoiceError: LocalizedError {
        case locked, invalid, unreadable, cooling, synthesis, model, silent
        var errorDescription: String? {
            switch self {
            case .locked: return "Unlock your journal to use My Voice."
            case .unreadable: return "Couldn’t open your saved voice. Check your account and unlock your journal, then retry."
            case .cooling: return "Let your device cool down before retrying My Voice."
            case .model: return "My Voice couldn’t load its speech models. Check your connection and retry."
            case .silent: return "My Voice produced no audible speech. Retry this reply."
            case .synthesis: return "The speech engine couldn’t play My Voice. Retry to reload it."
            case .invalid: return "Couldn’t prepare My Voice. Record again in a quiet place."
            }
        }
    }
}

actor PocketCallSpeaker {
    static let shared = PocketCallSpeaker()
    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "personal-voice")
    private var loading: Task<PocketTtsManager, Error>?
    private var cpuOnly = false

    func prepare() async throws -> PocketTtsManager {
        if let loading { return try await loading.value }
        let useCPU = cpuOnly
        let task = Task {
            if useCPU {
                let units = PocketTtsComputeUnits(
                    conditioner: .cpuOnly, flowLM: .cpuOnly, flowDecoder: .cpuOnly,
                    mimiDecoder: .cpuOnly, mimiEncoder: .cpuOnly)
                let manager = PocketTtsManager(computeUnits: units)
                try await manager.initialize()
                try Task.checkCancellation()
                return manager
            }
            // Avoid Metal when an active call continues behind the lock screen.
            let units = PocketTtsComputeUnits(
                conditioner: .cpuAndNeuralEngine, flowLM: .cpuAndNeuralEngine,
                flowDecoder: .cpuAndNeuralEngine, mimiDecoder: .cpuOnly, mimiEncoder: .cpuOnly)
            // The default rank-five graph targets the GPU. Use the ANE-compatible
            // graph on iPhone, retaining the original pack for offline upgrades.
            let preferred = PocketTtsManager(placement: .ane, computeUnits: units)
            do {
                try await preferred.initialize()
                try Task.checkCancellation()
                return preferred
            } catch {
                try Task.checkCancellation()
                let alternate = PocketTtsManager(computeUnits: units)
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
        cpuOnly = false
    }

    func enroll(_ url: URL) async throws -> PocketTtsVoiceData {
        let manager = try await prepare()
        try Task.checkCancellation()
        return try await manager.cloneVoice(from: url)
    }

    func render(_ text: String, voice: PocketTtsVoiceData) async throws -> [Float] {
        let manager: PocketTtsManager
        do {
            manager = try await prepare()
        } catch {
            try Task.checkCancellation()
            throw PersonalCallVoice.VoiceError.model
        }
        try Task.checkCancellation()
        let frames = try await manager.synthesizeStreaming(text: text, voiceData: voice)
        return try await Self.completePhrase(frames) { $0.samples }
    }

    // Never publish partial audio. A stalled producer can delay a phrase but
    // cannot starve the player mid-word or replay a prefix after a retry.
    nonisolated static func completePhrase<Frame: Sendable>(
        _ frames: AsyncThrowingStream<Frame, Error>, samplesOf: (Frame) -> [Float]
    ) async throws -> [Float] {
        var samples: [Float] = []
        for try await frame in frames {
            try Task.checkCancellation()
            samples.append(contentsOf: samplesOf(frame))
        }
        try Task.checkCancellation()
        guard samples.allSatisfy({ $0.isFinite }), VoiceAudioMeter.normalizedLevel(for: samples) > 0 else {
            throw PersonalCallVoice.VoiceError.silent
        }
        return samples
    }

    func speak(_ text: String, owner: String) async throws -> [Float] {
        let voice = try await PersonalCallVoice.load(for: owner)
        for attempt in 0...1 {
            try Task.checkCancellation()
            guard await PersonalCallVoice.owner == owner else { throw CancellationError() }
            let thermal = ProcessInfo.processInfo.thermalState
            guard thermal != .serious, thermal != .critical else { throw PersonalCallVoice.VoiceError.cooling }
            do {
                let samples = try await render(text, voice: voice)
                try Task.checkCancellation()
                guard await PersonalCallVoice.owner == owner else { throw CancellationError() }
                return samples
            } catch {
                try Task.checkCancellation()
                guard await PersonalCallVoice.owner == owner else { throw CancellationError() }
                let alreadyOnCPU = cpuOnly
                let code = (error as NSError).code
                Self.logger.error("Personal render failed cpu=\(alreadyOnCPU, privacy: .public) code=\(code, privacy: .public)")
                unload()
                guard attempt == 0, !alreadyOnCPU else { throw error }
                // Initialization alone does not prove Core ML can run this graph.
                // Retry the same complete phrase once and keep the working engine.
                cpuOnly = true
            }
        }
        throw PersonalCallVoice.VoiceError.synthesis
    }
}
