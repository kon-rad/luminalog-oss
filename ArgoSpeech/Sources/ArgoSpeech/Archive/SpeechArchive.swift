import CryptoKit
import Foundation

public enum SpeechArchiveError: Error, Equatable {
    case invalidKey
    case invalidArchive
    case unsupportedVersion
    case authenticationFailed
    case destinationNotEmpty
}

public enum SpeechArchiveContents: String, Codable, Sendable {
    case profileAndHistory
    case profileHistoryAndAudio
}

/// Authenticated portable archive. The caller supplies a 256-bit recovery key,
/// which must be stored outside this package; no key is written into the archive.
public enum SpeechArchive {
    private static let header = Data("ARGOSPEECH\u{00}1".utf8)

    private struct Manifest: Codable {
        let format: String
        let version: Int
        let contents: SpeechArchiveContents
        let createdAt: Date
        let profile: SpeechContextProfile
        let history: [SpeechHistoryRecord]
        let audio: [String: Data]
    }

    public static func export(
        profile: SpeechContextProfile,
        history: SpeechHistoryStore,
        contents: SpeechArchiveContents,
        to destination: URL,
        key: Data
    ) async throws {
        guard key.count == 32 else { throw SpeechArchiveError.invalidKey }
        try profile.validate()
        let records = try await history.records()
        var blobs: [String: Data] = [:]
        if contents == .profileHistoryAndAudio {
            for record in records {
                if let reference = record.audio {
                    blobs[reference.id] = try await history.readAudio(reference)
                }
            }
        }
        let manifest = Manifest(
            format: "argo-speech-archive", version: 1, contents: contents,
            createdAt: Date(), profile: profile, history: records, audio: blobs
        )
        let plaintext = try JSONEncoder.speechArchive.encode(manifest)
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key))
        guard let combined = sealed.combined else { throw SpeechArchiveError.invalidArchive }
        try (header + combined).write(to: destination, options: .atomic)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
        #endif
    }

    /// Authenticates and validates the whole archive before writing any record.
    /// Import requires a fresh store so failures cannot overwrite existing history.
    @discardableResult
    public static func `import`(
        from source: URL,
        into history: SpeechHistoryStore,
        key: Data
    ) async throws -> SpeechContextProfile {
        guard key.count == 32 else { throw SpeechArchiveError.invalidKey }
        let bytes = try Data(contentsOf: source)
        guard bytes.starts(with: header) else { throw SpeechArchiveError.invalidArchive }
        let sealed: AES.GCM.SealedBox
        do { sealed = try AES.GCM.SealedBox(combined: bytes.dropFirst(header.count)) }
        catch { throw SpeechArchiveError.invalidArchive }
        let plaintext: Data
        do { plaintext = try AES.GCM.open(sealed, using: SymmetricKey(data: key)) }
        catch { throw SpeechArchiveError.authenticationFailed }
        let manifest: Manifest
        do { manifest = try JSONDecoder.speechArchive.decode(Manifest.self, from: plaintext) }
        catch { throw SpeechArchiveError.invalidArchive }
        guard manifest.format == "argo-speech-archive" else { throw SpeechArchiveError.invalidArchive }
        guard manifest.version == 1 else { throw SpeechArchiveError.unsupportedVersion }
        try manifest.profile.validate()
        guard try await history.records().isEmpty else { throw SpeechArchiveError.destinationNotEmpty }
        guard Set(manifest.history.map(\.id)).count == manifest.history.count else { throw SpeechArchiveError.invalidArchive }
        let references = manifest.history.compactMap(\.audio)
        guard Set(references.map(\.id)).count == references.count else { throw SpeechArchiveError.invalidArchive }
        for record in manifest.history {
            guard !record.id.isEmpty, record.revision > 0, !record.deviceID.isEmpty else { throw SpeechArchiveError.invalidArchive }
        }
        if manifest.contents == .profileHistoryAndAudio {
            guard Set(manifest.audio.keys) == Set(references.map(\.id)) else { throw SpeechArchiveError.invalidArchive }
            for reference in references {
                guard UUID(uuidString: reference.id) != nil,
                      let blob = manifest.audio[reference.id],
                      SpeechHistoryStore.sha256(blob) == reference.sha256 else { throw SpeechArchiveError.invalidArchive }
            }
        } else if !manifest.audio.isEmpty {
            throw SpeechArchiveError.invalidArchive
        }
        // A transcript-only archive intentionally omits audio. Drop references so
        // restored records remain usable and cannot point at missing local blobs.
        do {
            for reference in references where manifest.contents == .profileHistoryAndAudio {
                try await history.restoreAudio(manifest.audio[reference.id]!, reference: reference)
            }
            for record in manifest.history {
                try await history.save(record.withAudio(manifest.contents == .profileHistoryAndAudio ? record.audio : nil))
            }
        } catch {
            try? await history.deleteAll()
            throw error
        }
        return manifest.profile
    }
}

private extension SpeechHistoryRecord {
    func withAudio(_ audio: SpeechAudioReference?) -> SpeechHistoryRecord {
        SpeechHistoryRecord(
            id: id, revision: revision, deviceID: deviceID,
            createdAt: createdAt, rawText: rawText, correctedText: correctedText,
            engine: engine, modelRevision: modelRevision,
            corrections: corrections, audio: audio
        )
    }
}
