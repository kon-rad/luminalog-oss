import CryptoKit
import Foundation

public struct SpeechModelManifest: Codable, Sendable, Equatable {
    public let id: String
    public let revision: String
    public let url: URL
    public let byteCount: Int64
    public let sha256: String
    public let license: String
    public let capabilities: SpeechEngineCapabilities

    public init(id: String, revision: String, url: URL, byteCount: Int64, sha256: String,
                license: String, capabilities: SpeechEngineCapabilities) {
        self.id = id
        self.revision = revision
        self.url = url
        self.byteCount = byteCount
        self.sha256 = sha256
        self.license = license
        self.capabilities = capabilities
    }

    /// The artifact revision and SHA-256 are pinned to the publisher's 2026-11-28
    /// Hugging Face response headers. The upstream model revision is d4ac992.
    public static let parakeetUnifiedQ4 = SpeechModelManifest(
        id: "parakeet-unified-en-0.6b-Q4_K_M",
        revision: "843b1b175ace04f5a89d379c79e2518c0d065b25",
        url: URL(string: "https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/843b1b175ace04f5a89d379c79e2518c0d065b25/parakeet-unified-en-0.6b-Q4_K_M.gguf")!,
        byteCount: 477_274_496,
        sha256: "a8bf3de2b393bd14ead5a858c3748d5e3b07a20fdeabdd3b498fba4f463fa929",
        license: "NVIDIA Open Model License",
        capabilities: .init(batch: true, streaming: true, contextualBiasing: false, wordTimings: true)
    )
}

public enum SpeechModelError: Error, Sendable {
    case invalidArtifact
    case insecureURL
}

/// Downloads one pinned artifact and verifies its size and digest before use.
public actor SpeechModelStore {
    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func installedModel(_ manifest: SpeechModelManifest) throws -> URL? {
        let destination = directory.appendingPathComponent(manifest.id + ".gguf")
        guard FileManager.default.fileExists(atPath: destination.path) else { return nil }
        try verify(destination, against: manifest)
        return destination
    }

    public func install(_ manifest: SpeechModelManifest) async throws -> URL {
        guard manifest.url.scheme == "https" else { throw SpeechModelError.insecureURL }
        if let installed = try installedModel(manifest) { return installed }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let (download, response) = try await URLSession.shared.download(from: manifest.url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SpeechModelError.invalidArtifact }
        try verify(download, against: manifest)
        let destination = directory.appendingPathComponent(manifest.id + ".gguf")
        let temporary = directory.appendingPathComponent(UUID().uuidString + ".partial")
        try FileManager.default.copyItem(at: download, to: temporary)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return destination
    }

    private func verify(_ file: URL, against manifest: SpeechModelManifest) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        var bytes: Int64 = 0
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            digest.update(data: chunk)
            bytes += Int64(chunk.count)
            if bytes > manifest.byteCount { throw SpeechModelError.invalidArtifact }
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard bytes == manifest.byteCount, hash == manifest.sha256 else {
            throw SpeechModelError.invalidArtifact
        }
    }
}
