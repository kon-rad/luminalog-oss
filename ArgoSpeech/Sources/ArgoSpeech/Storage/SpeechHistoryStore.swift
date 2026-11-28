import CryptoKit
import Foundation
import SQLite3

public struct SpeechStoredCorrection: Codable, Sendable, Equatable {
    public let raw: String
    public let replacement: String
    public let ruleID: String
    public let reason: String

    public init(raw: String, replacement: String, ruleID: String, reason: String) {
        self.raw = raw
        self.replacement = replacement
        self.ruleID = ruleID
        self.reason = reason
    }
}

public struct SpeechAudioReference: Codable, Sendable, Equatable {
    public let id: String
    public let format: String
    public let durationSeconds: Double
    public let sha256: String

    public init(id: String, format: String, durationSeconds: Double, sha256: String) {
        self.id = id
        self.format = format
        self.durationSeconds = durationSeconds
        self.sha256 = sha256
    }
}

public struct SpeechHistoryRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let revision: Int
    public let deviceID: String
    public let createdAt: Date
    public let rawText: String
    public let correctedText: String
    public let engine: String
    public let modelRevision: String
    public let corrections: [SpeechStoredCorrection]
    public let audio: SpeechAudioReference?

    public init(
        id: String = UUID().uuidString, revision: Int = 1, deviceID: String,
        createdAt: Date = Date(), rawText: String, correctedText: String,
        engine: String, modelRevision: String,
        corrections: [SpeechStoredCorrection] = [], audio: SpeechAudioReference? = nil
    ) {
        self.id = id
        self.revision = revision
        self.deviceID = deviceID
        self.createdAt = createdAt
        self.rawText = rawText
        self.correctedText = correctedText
        self.engine = engine
        self.modelRevision = modelRevision
        self.corrections = corrections
        self.audio = audio
    }
}

public enum SpeechHistoryError: Error, Equatable {
    case invalidRecord
    case database(String)
    case missingAudio(String)
    case audioHashMismatch(String)
}

/// An optional, device-local store. The host decides whether to call `save` at all.
/// SQLite text and audio files are protected by the host's sandbox and file protection.
public actor SpeechHistoryStore {
    public let directory: URL
    private var databaseURL: URL { directory.appendingPathComponent("history.sqlite") }
    private var audioDirectory: URL { directory.appendingPathComponent("audio", isDirectory: true) }

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("audio", isDirectory: true), withIntermediateDirectories: true)
        let db = try Self.open(directory.appendingPathComponent("history.sqlite"))
        defer { sqlite3_close(db) }
        try Self.execute(db, "CREATE TABLE IF NOT EXISTS history (id TEXT PRIMARY KEY, revision INTEGER NOT NULL, created_at REAL NOT NULL, payload BLOB NOT NULL)")
        try Self.execute(db, "CREATE INDEX IF NOT EXISTS history_created_at ON history(created_at DESC)")
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: databaseURL.path)
        #endif
    }

    public func save(_ record: SpeechHistoryRecord) throws {
        guard !record.id.isEmpty, record.revision > 0, !record.deviceID.isEmpty else { throw SpeechHistoryError.invalidRecord }
        if let audio = record.audio { _ = try readAudio(audio) }
        let payload = try JSONEncoder.speechArchive.encode(record)
        let db = try Self.open(databaseURL)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO history(id, revision, created_at, payload) VALUES (?, ?, ?, ?)", -1, &statement, nil) == SQLITE_OK else {
            throw SpeechHistoryError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, record.id, -1, Self.transient)
        sqlite3_bind_int64(statement, 2, Int64(record.revision))
        sqlite3_bind_double(statement, 3, record.createdAt.timeIntervalSince1970)
        _ = payload.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, 4, bytes.baseAddress, Int32(bytes.count), Self.transient)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SpeechHistoryError.database(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func records() throws -> [SpeechHistoryRecord] {
        let db = try Self.open(databaseURL)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT payload FROM history ORDER BY created_at DESC, id", -1, &statement, nil) == SQLITE_OK else {
            throw SpeechHistoryError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var result: [SpeechHistoryRecord] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            let count = Int(sqlite3_column_bytes(statement, 0))
            guard let pointer = sqlite3_column_blob(statement, 0) else { throw SpeechHistoryError.invalidRecord }
            result.append(try JSONDecoder.speechArchive.decode(SpeechHistoryRecord.self, from: Data(bytes: pointer, count: count)))
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw SpeechHistoryError.database(String(cString: sqlite3_errmsg(db))) }
        return result
    }

    public func delete(id: String) throws {
        let audioID = try records().first(where: { $0.id == id })?.audio?.id
        let db = try Self.open(databaseURL)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM history WHERE id = ?", -1, &statement, nil) == SQLITE_OK else {
            throw SpeechHistoryError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, Self.transient)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw SpeechHistoryError.database(String(cString: sqlite3_errmsg(db))) }
        if let audioID { try? FileManager.default.removeItem(at: audioURL(id: audioID)) }
    }

    public func deleteAll() throws {
        let db = try Self.open(databaseURL)
        defer { sqlite3_close(db) }
        try Self.execute(db, "DELETE FROM history")
        let files = try FileManager.default.contentsOfDirectory(at: audioDirectory, includingPropertiesForKeys: nil)
        for file in files { try FileManager.default.removeItem(at: file) }
    }

    public func saveAudio(_ data: Data, format: String, durationSeconds: Double) throws -> SpeechAudioReference {
        guard !data.isEmpty, !format.isEmpty, durationSeconds.isFinite, durationSeconds >= 0 else { throw SpeechHistoryError.invalidRecord }
        let id = UUID().uuidString
        let hash = Self.sha256(data)
        let destination = audioURL(id: id)
        try data.write(to: destination, options: .atomic)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
        #endif
        return SpeechAudioReference(id: id, format: format, durationSeconds: durationSeconds, sha256: hash)
    }

    public func readAudio(_ reference: SpeechAudioReference) throws -> Data {
        let url = audioURL(id: reference.id)
        guard FileManager.default.fileExists(atPath: url.path) else { throw SpeechHistoryError.missingAudio(reference.id) }
        let data = try Data(contentsOf: url)
        guard Self.sha256(data) == reference.sha256 else { throw SpeechHistoryError.audioHashMismatch(reference.id) }
        return data
    }

    public func deleteAudio(id: String) throws {
        let url = audioURL(id: id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    public func restoreAudio(_ data: Data, reference: SpeechAudioReference) throws {
        guard UUID(uuidString: reference.id) != nil,
              Self.sha256(data) == reference.sha256 else { throw SpeechHistoryError.audioHashMismatch(reference.id) }
        let destination = audioURL(id: reference.id)
        try data.write(to: destination, options: .atomic)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
        #endif
    }

    private func audioURL(id: String) -> URL {
        // Stable IDs are opaque UUIDs; never allow imported IDs to escape this directory.
        audioDirectory.appendingPathComponent(UUID(uuidString: id)?.uuidString ?? "invalid", isDirectory: false)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func open(_ url: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            let reason = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw SpeechHistoryError.database(reason)
        }
        return db
    }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw SpeechHistoryError.database(String(cString: sqlite3_errmsg(db)))
        }
    }
}

extension JSONEncoder {
    static var speechArchive: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var speechArchive: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
