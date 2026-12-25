import Foundation
import CryptoKit

enum MediaCacheError: Error {
    case invalidHTTPResponse
    case httpStatus(Int)
    case invalidMedia
    case keyUnavailable
}

/// Downloads encrypted media and caches plaintext for local playback. Object
/// keys may be opaque, so the local extension follows the actual media format.
actor MediaContentCache {
    typealias Fetch = @Sendable (URL) async throws -> URL

    private let directory: URL
    private let fetch: Fetch
    private var inFlight: [String: Task<URL, Error>] = [:]
    private static let extensions = ["argodoc", "m4a", "mp4", "mov", "jpg", "jpeg", "png", "heic", "heif",
                                     "gif", "webp", "avif", "tiff", "bmp", "caf", "wav", "mp3", "aac", "flac"]

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("media", isDirectory: true)
    }

    init(directory: URL = MediaContentCache.defaultDirectory,
         fetch: @escaping Fetch = MediaContentCache.urlSessionFetch) {
        self.directory = directory
        self.fetch = fetch
    }

    /// Never admit an S3 error response as plaintext media.
    static func validateHTTPResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw MediaCacheError.invalidHTTPResponse }
        guard (200..<300).contains(http.statusCode) else { throw MediaCacheError.httpStatus(http.statusCode) }
    }

    static let urlSessionFetch: Fetch = { url in
        let (tmp, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try validateHTTPResponse(response)
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }

    /// Read only a bounded prefix of each cached file. Migrate old opaque
    /// filenames on demand and discard historical S3 XML error bodies.
    func cachedFileURL(for s3Key: String, key: SymmetricKey?) throws -> URL? {
        for candidate in candidateURLs(for: s3Key) where FileManager.default.fileExists(atPath: candidate.path) {
            let header = try Self.header(candidate)
            if Self.isErrorPayload(header) {
                try FileManager.default.removeItem(at: candidate)
                continue
            }
            if header.starts(with: MediaCipher.magic) {
                // Older clients could copy ciphertext into the plaintext cache
                // before their key loaded. Recover it without a network request.
                guard let key else { throw MediaCacheError.keyUnavailable }
                let staging = directory.appendingPathComponent("staging-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: staging) }
                try MediaCipher(key: key).decryptFile(at: candidate, to: staging)
                let result = try install(staging, for: s3Key, fallbackExtension: candidate.pathExtension)
                if result != candidate { try FileManager.default.removeItem(at: candidate) }
                return result
            }
            let ext = Self.mediaExtension(header) ?? validExtension(candidate.pathExtension)
            guard let ext else { continue }
            let dest = baseURL(for: s3Key).appendingPathExtension(ext)
            if candidate != dest { try move(candidate, to: dest) }
            return dest
        }
        return nil
    }

    /// Concurrent calls for the same object share the remote download/decrypt.
    func fileURL(for s3Key: String, from remoteURL: URL, key: SymmetricKey?) async throws -> URL {
        if let cached = try cachedFileURL(for: s3Key, key: key) { return cached }
        if let existing = inFlight[s3Key] { return try await existing.value }

        let task = Task<URL, Error> { [fetch, directory] in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let downloaded = try await fetch(remoteURL)
            defer { try? FileManager.default.removeItem(at: downloaded) }
            try Task.checkCancellation()
            let staging = directory.appendingPathComponent("staging-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: staging) }
            if try Self.header(downloaded).starts(with: MediaCipher.magic) {
                guard let key else { throw MediaCacheError.keyUnavailable }
                try MediaCipher(key: key).decryptFile(at: downloaded, to: staging)
            } else {
                try FileManager.default.copyItem(at: downloaded, to: staging)
            }
            return try install(staging, for: s3Key, fallbackExtension: (s3Key as NSString).pathExtension)
        }
        inFlight[s3Key] = task
        defer { inFlight[s3Key] = nil }
        return try await task.value
    }

    /// Seed the original so saved media plays before the upload completes.
    func seed(plaintext fileURL: URL, for s3Key: String) throws {
        if try cachedFileURL(for: s3Key, key: nil) != nil { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent("seed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: fileURL, to: staging)
        let fallback = validExtension(fileURL.pathExtension) ?? (s3Key as NSString).pathExtension
        _ = try install(staging, for: s3Key, fallbackExtension: fallback)
    }

    func remove(s3Key: String) async throws {
        if let task = inFlight[s3Key] {
            task.cancel()
            _ = await task.result
        }
        for file in candidateURLs(for: s3Key) where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    func purge() {
        for task in inFlight.values { task.cancel() }
        try? FileManager.default.removeItem(at: directory)
    }

    private func baseURL(for s3Key: String) -> URL {
        let digest = SHA256.hash(data: Data(s3Key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    private func validExtension(_ ext: String) -> String? {
        let lower = ext.lowercased()
        return Self.extensions.contains(lower) ? lower : nil
    }

    /// A fixed set of candidates avoids scanning the whole cache directory.
    private func candidateURLs(for s3Key: String) -> [URL] {
        let base = baseURL(for: s3Key)
        let legacy = (s3Key as NSString).pathExtension
        var candidates = legacy.isEmpty ? [] : [base.appendingPathExtension(legacy)]
        candidates += Self.extensions.map { base.appendingPathExtension($0) }
        candidates.append(base)
        var seen = Set<URL>()
        return candidates.filter { seen.insert($0).inserted }
    }

    private func install(_ source: URL, for s3Key: String, fallbackExtension: String) throws -> URL {
        let header = try Self.header(source)
        guard !Self.isErrorPayload(header), !header.starts(with: MediaCipher.magic),
              let ext = Self.mediaExtension(header) ?? validExtension(fallbackExtension) else {
            throw MediaCacheError.invalidMedia
        }
        let dest = baseURL(for: s3Key).appendingPathExtension(ext)
        try move(source, to: dest)
        return dest
    }

    private func move(_ source: URL, to dest: URL) throws {
        if FileManager.default.fileExists(atPath: dest.path) {
            // Atomic replacement keeps any prior file until the new bytes are ready.
            _ = try FileManager.default.replaceItemAt(dest, withItemAt: source)
        } else {
            try FileManager.default.moveItem(at: source, to: dest)
        }
    }

    private static func header(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: 512) ?? Data()
    }

    private static func isErrorPayload(_ header: Data) -> Bool {
        if header.isEmpty { return true }
        let prefix = String(decoding: header, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return prefix.hasPrefix("<error") || prefix.hasPrefix("<?xml") && prefix.contains("<error")
            || prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
    }

    /// Bounded signature detection. ISO BMFF uses brands for M4A, QuickTime,
    /// HEIF and AVIF; other MP4 containers play with the .mp4 suffix.
    private static func mediaExtension(_ data: Data) -> String? {
        if data.starts(with: DocumentFile.magic) { return "argodoc" }
        let bytes = [UInt8](data)
        if bytes.starts(with: [0xff, 0xd8, 0xff]) { return "jpg" }
        if bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { return "png" }
        if data.starts(with: Data("GIF8".utf8)) { return "gif" }
        if data.starts(with: Data("caff".utf8)) { return "caf" }
        if data.starts(with: Data("fLaC".utf8)) { return "flac" }
        if data.starts(with: Data("ID3".utf8)) { return "mp3" }
        if data.starts(with: Data("BM".utf8)) { return "bmp" }
        if bytes.starts(with: [0x49, 0x49, 0x2a, 0]) || bytes.starts(with: [0x4d, 0x4d, 0, 0x2a]) { return "tiff" }
        if bytes.count >= 2, bytes[0] == 0xff, bytes[1] & 0xe0 == 0xe0 {
            return bytes[1] & 0xf6 == 0xf0 ? "aac" : "mp3"
        }
        guard bytes.count >= 12 else { return nil }
        let first = String(decoding: bytes[0..<4], as: UTF8.self)
        let type = String(decoding: bytes[4..<8], as: UTF8.self)
        let brand = String(decoding: bytes[8..<12], as: UTF8.self)
        if first == "RIFF" { return brand == "WEBP" ? "webp" : brand == "WAVE" ? "wav" : nil }
        guard type == "ftyp" else { return nil }
        if ["M4A ", "M4B ", "M4P "].contains(brand) { return "m4a" }
        if brand == "qt  " { return "mov" }
        if ["avif", "avis"].contains(brand) { return "avif" }
        if ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs"].contains(brand) { return "heic" }
        if ["mif1", "msf1"].contains(brand) { return "heif" }
        return "mp4"
    }
}
