import ArgoSpeech
import CryptoKit
import Foundation

struct SpeechRetentionPolicy: Codable, Sendable, Equatable {
    var transcripts: Bool
    var audio: Bool

    /// Speech history is no longer kept. Transcripts already live in the journal
    /// entry, and the audio copies grew without limit on the phone. The fields
    /// stay so saved settings and archives still decode; both are always off.
    init(transcripts: Bool = false, audio: Bool = false) {
        self.transcripts = false
        self.audio = false
    }

    init(from decoder: Decoder) throws {
        transcripts = false
        audio = false
    }
}

enum ArgoSpeechAccountStoreError: Error {
    case missingAccount
    case missingProfile
    case audioMetadataRequired
}

/// Account-bound local storage for the opt-in speech pilot. A new actor is made
/// for each authenticated account; raw account IDs never become path components.
actor ArgoSpeechAccountStore {
    let directory: URL
    private let profileURL: URL
    private let retentionURL: URL
    private let historyDirectory: URL
    private var historyStore: SpeechHistoryStore?

    init(accountID: String, baseDirectory: URL? = nil) throws {
        guard !accountID.isEmpty else { throw ArgoSpeechAccountStoreError.missingAccount }
        let base = baseDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory,
                                                               in: .userDomainMask)[0]
        let accountHash = SHA256.hash(data: Data(accountID.utf8))
            .map { String(format: "%02x", $0) }.joined()
        directory = base.appendingPathComponent("ArgoSpeech/Profiles", isDirectory: true)
            .appendingPathComponent(accountHash, isDirectory: true)
        profileURL = directory.appendingPathComponent("profile.json")
        retentionURL = directory.appendingPathComponent("retention.json")
        historyDirectory = directory.appendingPathComponent("history", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.protect(directory)
    }

    func loadProfile() throws -> SpeechContextProfile? {
        guard FileManager.default.fileExists(atPath: profileURL.path) else { return nil }
        return try SpeechContextProfile.load(from: profileURL)
    }

    func saveProfile(_ profile: SpeechContextProfile) throws {
        try profile.write(to: profileURL)
        try Self.protect(profileURL)
    }

    func deleteProfile() throws {
        if FileManager.default.fileExists(atPath: profileURL.path) {
            try FileManager.default.removeItem(at: profileURL)
        }
    }

    func retention() throws -> SpeechRetentionPolicy {
        guard FileManager.default.fileExists(atPath: retentionURL.path) else { return .init() }
        return try JSONDecoder().decode(SpeechRetentionPolicy.self, from: Data(contentsOf: retentionURL))
    }

    func setRetention(_ policy: SpeechRetentionPolicy) throws {
        let sanitized = SpeechRetentionPolicy(transcripts: policy.transcripts, audio: policy.audio)
        try JSONEncoder().encode(sanitized).write(to: retentionURL, options: .atomic)
        try Self.protect(retentionURL)
    }

    /// History disabled means no database or audio file is created by capture.
    @discardableResult
    func saveResult(_ result: SpeechResult, audio: Data? = nil, audioFormat: String? = nil,
                    durationSeconds: Double? = nil, deviceID: String) async throws -> SpeechHistoryRecord? {
        let policy = try retention()
        guard policy.transcripts else { return nil }
        let store = try history()
        var reference: SpeechAudioReference?
        if policy.audio, let audio {
            guard let audioFormat, let durationSeconds else { throw ArgoSpeechAccountStoreError.audioMetadataRequired }
            reference = try await store.saveAudio(audio, format: audioFormat, durationSeconds: durationSeconds)
        }
        let corrections = result.corrections.map {
            SpeechStoredCorrection(raw: $0.rawSpan, replacement: $0.replacement,
                                   ruleID: $0.ruleID, reason: $0.reason)
        }
        let record = SpeechHistoryRecord(deviceID: deviceID, rawText: result.rawText,
                                         correctedText: result.correctedText, engine: result.engineID,
                                         modelRevision: result.modelRevision,
                                         corrections: corrections, audio: reference)
        do { try await store.save(record) }
        catch {
            if let reference { try? await store.deleteAudio(id: reference.id) }
            throw error
        }
        return record
    }

    func records() async throws -> [SpeechHistoryRecord] {
        guard FileManager.default.fileExists(atPath: historyDirectory.appendingPathComponent("history.sqlite").path) else { return [] }
        return try await history().records()
    }

    func deleteHistory() async throws {
        guard FileManager.default.fileExists(atPath: historyDirectory.path) else { return }
        try await history().deleteAll()
    }

    func deleteRecord(id: String) async throws {
        guard FileManager.default.fileExists(atPath: historyDirectory.path) else { return }
        try await history().delete(id: id)
    }

    func readAudio(_ reference: SpeechAudioReference) async throws -> Data {
        try await history().readAudio(reference)
    }

    func exportProfile(to destination: URL) throws {
        guard let profile = try loadProfile() else { throw ArgoSpeechAccountStoreError.missingProfile }
        try profile.write(to: destination)
        try Self.protect(destination)
    }

    func importProfile(from source: URL) throws {
        let profile = try SpeechContextProfile.load(from: source)
        try saveProfile(profile)
    }

    func exportArchive(to destination: URL, key: Data, includeAudio: Bool) async throws {
        guard let profile = try loadProfile() else { throw ArgoSpeechAccountStoreError.missingProfile }
        try await SpeechArchive.export(profile: profile, history: history(),
                                       contents: includeAudio ? .profileHistoryAndAudio : .profileAndHistory,
                                       to: destination, key: key)
    }

    func importArchive(from source: URL, key: Data) async throws {
        let profile = try await SpeechArchive.import(from: source, into: history(), key: key)
        try saveProfile(profile)
    }

    func deleteAll() throws {
        historyStore = nil
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func history() throws -> SpeechHistoryStore {
        if let historyStore { return historyStore }
        let store = try SpeechHistoryStore(directory: historyDirectory)
        historyStore = store
        return store
    }

    private static func protect(_ url: URL) throws {
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
    }
}
