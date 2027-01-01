import Foundation
import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Errors specific to media upload.
enum MediaUploaderError: LocalizedError {
    case noUploadURL
    case noViewURL
    case uploadFailed(statusCode: Int)

    var errorDescription: String? {
        switch self {
        case .noUploadURL: return "The server did not return an upload URL."
        case .noViewURL: return "The server did not return a view URL."
        case .uploadFailed(let code): return "Upload failed (\(code))."
        }
    }
}

/// `MediaUploader` backed by the proxy's S3 presign routes (spec §4.1, §5.3):
/// request a presigned PUT, upload the file (streamed from disk, never fully
/// loaded into memory), return the stored `MediaItem`.
@MainActor
final class ProxyMediaUploader: MediaUploader {

    private let api: ProxyAPIClient
    private let keys: UserKeyStore
    private let session: URLSession
    private let auth: AuthService?

    /// In-memory cache of short-TTL view URLs keyed by s3Key.
    private var viewURLCache: [String: (url: URL, expiresAt: Date)] = [:]

    /// Decrypts + caches media for display (off the main actor).
    private let contentCache = MediaContentCache()

    init(api: ProxyAPIClient, keys: UserKeyStore, session: URLSession = .shared, auth: AuthService? = nil) {
        self.api = api
        self.keys = keys
        self.session = session
        self.auth = auth
    }

    /// Set by the app wiring. Returns the media route of a vault account, or nil
    /// for a Firestore account, whose uploads go through the media routes as before.
    var markdownRoute: (@MainActor () async throws -> MarkdownJournalRepository?)?
    var vaultRoute: (@MainActor () async throws -> VaultMediaRoute?)?

    private func requireOwner(_ owner: String?) throws {
        guard let auth else { return }
        guard let owner, auth.currentUserId == owner, keys.ownerID == owner else {
            throw CryptoUnavailableError.keyNotLoaded
        }
    }

    func storeChatImage(_ data: Data, owner: String) async throws -> String {
        try requireOwner(owner)
        guard let key = keys.currentDataKey else { throw CryptoUnavailableError.keyNotLoaded }
        if let journals = try await markdownRoute?(), journals.uid == owner {
            try requireOwner(owner)
            return try journals.files.prepareMedia(data, name: "image.jpg", mime: "image/jpeg")
        }
        guard let route = try await vaultRoute?(), route.uid == owner else { throw MediaUploaderError.noUploadURL }
        let ref = VaultFormat.newObjectKey()
        var request = URLRequest(url: try await route.uploadURL(ref))
        request.httpMethod = "PUT"
        request.setValue(VaultMediaRoute.contentType, forHTTPHeaderField: "Content-Type")
        try requireOwner(owner)
        let (_, response) = try await session.upload(for: request, from: MediaCipher(key: key).sealPhoto(data))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw MediaUploaderError.noUploadURL }
        try requireOwner(owner)
        return ref
    }

    func chatImage(_ ref: String, owner: String) async throws -> Data {
        try requireOwner(owner)
        guard let key = keys.currentDataKey else { throw CryptoUnavailableError.keyNotLoaded }
        let data: Data
        if let journals = try await markdownRoute?(), journals.uid == owner, ref.hasPrefix("assets/") {
            data = try await journals.files.media(ref)
        } else {
            guard let route = try await vaultRoute?(), route.uid == owner, ref.hasPrefix(VaultFormat.objectPrefix)
            else { throw MediaUploaderError.noUploadURL }
            let (ciphertext, _) = try await session.data(from: route.downloadURL(ref))
            data = try MediaCipher(key: key).openPhoto(ciphertext)
        }
        try requireOwner(owner)
        return data
    }

    // MARK: - DTOs

    private struct UploadURLsRequest: Encodable {
        struct File: Encodable {
            let kind: String
            let ext: String
            let contentType: String
            let bytes: Int
            let journalId: String
            /// When set, the server reuses this stable key instead of minting a
            /// new one (Task 1) — lets a background upload re-presign the SAME key.
            var s3Key: String?
        }
        let files: [File]
    }

    private struct UploadURLsResponse: Decodable {
        struct File: Decodable {
            let s3Key: String
            let uploadUrl: URL
        }
        let files: [File]
    }

    private struct ViewURLsRequest: Encodable {
        let s3Keys: [String]
    }

    private struct ViewURLsResponse: Decodable {
        struct Entry: Decodable {
            let s3Key: String
            let viewUrl: URL
        }
        let urls: [Entry]
    }

    // MARK: - MediaUploader

    func upload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> MediaItem {
        try await upload(fileURL: fileURL, kind: kind, journalId: journalId, reserveKey: nil)
    }

    func uploadRecording(fileURL: URL, chatId: String, reserveKey: @escaping (String) async throws -> Void) async throws -> MediaItem {
        try await upload(fileURL: fileURL, kind: .audio, journalId: chatId, reserveKey: reserveKey)
    }

    private func upload(fileURL: URL, kind: MediaKind, journalId: String,
                        reserveKey: ((String) async throws -> Void)?) async throws -> MediaItem {
        let owner = auth?.currentUserId
        try requireOwner(owner)
        guard let dek = keys.currentDataKey else { throw CryptoUnavailableError.keyNotLoaded }
        if let journals = try await markdownRoute?() {
            let mime = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            let ref = try await journals.files.prepareFile(fileURL, name: fileURL.lastPathComponent, mime: mime)
            let item = await Self.mediaItem(s3Key: VaultRecordMapping.storageKey(forRef: ref, uid: journals.uid),
                                            kind: kind, fileURL: fileURL)
            try requireOwner(owner)
            try await reserveKey?(item.s3Key)
            return item
        }
        let cipher = MediaCipher(key: dek)

        // Encrypt to a temp file and upload the ciphertext (spec §7). Metadata is
        // still probed from the ORIGINAL plaintext so dimensions/duration are accurate.
        let encryptedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: encryptedURL) }
        try cipher.encryptFile(at: fileURL, to: encryptedURL)

        let attributes = try FileManager.default.attributesOfItem(atPath: encryptedURL.path)
        let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
        let ext = fileURL.pathExtension.isEmpty ? Self.defaultExtension(for: kind)
                                                : fileURL.pathExtension
        // Ciphertext is opaque; sign + send as octet-stream.
        let contentType = "application/octet-stream"

        // For images, also produce a small encrypted thumbnail uploaded as a
        // second object. ~400 px longest edge is retina-crisp at list/detail sizes.
        var thumbEncryptedURL: URL?
        if kind == .image, let thumbData = Self.thumbnailData(from: fileURL, maxEdge: 400) {
            let thumbPlain = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
            let thumbEnc = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try thumbData.write(to: thumbPlain)
            defer { try? FileManager.default.removeItem(at: thumbPlain) }
            try cipher.encryptFile(at: thumbPlain, to: thumbEnc)
            thumbEncryptedURL = thumbEnc
        }
        defer { if let t = thumbEncryptedURL { try? FileManager.default.removeItem(at: t) } }

        var requestFiles: [UploadURLsRequest.File] = [
            .init(kind: kind.rawValue, ext: ext, contentType: contentType,
                  bytes: byteCount, journalId: journalId)
        ]
        if let thumbEncryptedURL {
            let thumbBytes = ((try? FileManager.default.attributesOfItem(atPath: thumbEncryptedURL.path))?[.size] as? NSNumber)?.intValue ?? 0
            requestFiles.append(
                .init(kind: MediaKind.image.rawValue, ext: "jpg", contentType: contentType,
                      bytes: thumbBytes, journalId: journalId)
            )
        }

        let allocated = try await allocate(requestFiles)
        guard let presigned = allocated.first else {
            throw MediaUploaderError.noUploadURL
        }

        try await reserveKey?(presigned.s3Key)
        try requireOwner(owner)
        var request = URLRequest(url: presigned.uploadUrl)
        request.httpMethod = "PUT"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        SignedUploadHeaders.shared.apply(to: &request)
        // Stream the ciphertext from disk so large videos never sit in memory.
        let (_, uploadResponse) = try await session.upload(for: request, fromFile: encryptedURL)
        if let http = uploadResponse as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw MediaUploaderError.uploadFailed(statusCode: http.statusCode)
        }

        // Upload the thumbnail object if we have one (index 1 in the response).
        var thumbnailS3Key: String?
        if let thumbEncryptedURL, allocated.count > 1 {
            try requireOwner(owner)
            let thumbPresigned = allocated[1]
            var thumbRequest = URLRequest(url: thumbPresigned.uploadUrl)
            thumbRequest.httpMethod = "PUT"
            thumbRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
            SignedUploadHeaders.shared.apply(to: &thumbRequest)
            let (_, thumbResponse) = try await session.upload(for: thumbRequest, fromFile: thumbEncryptedURL)
            if let http = thumbResponse as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                thumbnailS3Key = thumbPresigned.s3Key
            }
        }

        // Metadata from the plaintext original.
        return await Self.mediaItem(s3Key: presigned.s3Key, kind: kind, fileURL: fileURL,
                                    thumbnailS3Key: thumbnailS3Key)
    }

    func presignUpload(s3Key: String?, kind: MediaKind, ext: String, bytes: Int,
                       journalId: String) async throws -> (s3Key: String, url: URL) {
        // Ciphertext is opaque; sign + send as octet-stream.
        let allocated = try await allocate([
            .init(kind: kind.rawValue, ext: ext, contentType: "application/octet-stream",
                  bytes: bytes, journalId: journalId, s3Key: s3Key)
        ])
        guard let presigned = allocated.first else {
            throw MediaUploaderError.noUploadURL
        }
        return (presigned.s3Key, presigned.uploadUrl)
    }

    /// Storage keys and upload URLs for new files. For a vault account they are
    /// fresh objects under `vault/objects/` in the account's own storage root,
    /// signed by the vault object route. A file that already has a key from
    /// before the account was switched keeps using the media route.
    private func allocate(_ files: [UploadURLsRequest.File]) async throws -> [(s3Key: String, uploadUrl: URL)] {
        if let route = try await vaultRoute?(),
           files.allSatisfy({ $0.s3Key == nil || route.ref(forStorageKey: $0.s3Key ?? "") != nil }) {
            var out: [(s3Key: String, uploadUrl: URL)] = []
            for file in files {
                let key = file.s3Key ?? route.newStorageKey()
                guard let ref = route.ref(forStorageKey: key) else { throw MediaUploaderError.noUploadURL }
                out.append((key, try await route.uploadURL(ref)))
            }
            return out
        }
        let response: UploadURLsResponse = try await api.post(
            path: "/v1/media/upload-urls",
            body: UploadURLsRequest(files: files)
        )
        return response.files.map { ($0.s3Key, $0.uploadUrl) }
    }

    /// Durable directory for staged upload ciphertext — `Application Support/
    /// PendingUploads`, a SIBLING of the upload journal's `Uploads` dir. Deliberately
    /// NOT the temporary directory: iOS purges `tmp/` across relaunches and under
    /// storage pressure, so a bad-connection upload that hadn't finished would lose
    /// its bytes and become unrecoverable (the journal's fail-fast then drops the
    /// record → "Upload didn't finish" with a Retry that can't do anything). Staging
    /// here keeps the ciphertext alive until the upload SUCCEEDS (UploadManager
    /// cleans it up) or is explicitly abandoned, so cross-launch retry actually works.
    /// Excluded from iCloud backup (transient artifact, re-derivable in principle).
    /// `nonisolated` — touches only `FileManager`, so it needs no main-actor hop.
    nonisolated static func stagingDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = base.appendingPathComponent("PendingUploads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    func prepareUpload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> PreparedUpload {
        let owner = auth?.currentUserId
        try requireOwner(owner)
        guard let dek = keys.currentDataKey else { throw CryptoUnavailableError.keyNotLoaded }
        let cipher = MediaCipher(key: dek)

        // Encrypt to a STABLE, DURABLE file (NOT deleted here — the caller/UploadManager
        // owns its lifecycle once it is staged in the journal). Durable (Application
        // Support), not tmp, so a not-yet-uploaded ciphertext survives relaunch/purge
        // and stays retryable. Metadata is still probed from the ORIGINAL plaintext so
        // dimensions/duration are accurate.
        let encryptedURL = Self.stagingDirectory()
            .appendingPathComponent(UUID().uuidString)
        try cipher.encryptFile(at: fileURL, to: encryptedURL)

        let attributes = try FileManager.default.attributesOfItem(atPath: encryptedURL.path)
        let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
        let ext = fileURL.pathExtension.isEmpty ? Self.defaultExtension(for: kind)
                                                : fileURL.pathExtension

        // On SUCCESS, ownership of the ciphertext temp file transfers to the
        // caller/UploadManager (so we do NOT delete it here). But if anything
        // AFTER encryptFile throws (e.g. presign fails), the ciphertext would be
        // orphaned — so remove it before rethrowing.
        do {
            // MINT a stable key up front so a relaunch can re-presign the same object.
            let (s3Key, _) = try await presignUpload(
                s3Key: nil, kind: kind, ext: ext, bytes: byteCount, journalId: journalId)

            // Metadata from the plaintext original (audio/video have no thumbnail here).
            let item = await Self.mediaItem(s3Key: s3Key, kind: kind, fileURL: fileURL,
                                            thumbnailS3Key: nil)
            try requireOwner(owner)
            return PreparedUpload(encryptedFileURL: encryptedURL, s3Key: s3Key, mediaItem: item)
        } catch {
            try? FileManager.default.removeItem(at: encryptedURL)
            throw error
        }
    }

    func viewURL(for s3Key: String) async throws -> URL {
        if let cached = cachedViewURL(for: s3Key) { return cached }

        if let route = try await vaultRoute?(), let ref = route.ref(forStorageKey: s3Key) {
            let url = try await route.downloadURL(ref)
            // Signed vault URLs are short-lived: cached for four minutes only.
            cacheViewURL(url, for: s3Key, expiresAt: Date().addingTimeInterval(4 * 60))
            return url
        }

        let response: ViewURLsResponse = try await api.post(
            path: "/v1/media/view-urls",
            body: ViewURLsRequest(s3Keys: [s3Key])
        )
        guard let entry = response.urls.first(where: { $0.s3Key == s3Key }) else {
            throw MediaUploaderError.noViewURL
        }

        // Presigned GETs have a 1 h TTL (spec §5.3); refresh a bit early.
        cacheViewURL(entry.viewUrl, for: s3Key, expiresAt: Date().addingTimeInterval(50 * 60))
        return entry.viewUrl
    }

    func localFileURL(for s3Key: String) async throws -> URL {
        let owner = auth?.currentUserId
        try requireOwner(owner)
        if let owner, !s3Key.hasPrefix("users/\(owner)/") { throw MediaUploaderError.noViewURL }
        let key = keys.currentDataKey
        let local: URL
        if let cached = try await contentCache.cachedFileURL(for: s3Key, key: key) {
            local = cached
        } else {
            if let journals = try await markdownRoute?() {
                guard let ref = VaultRecordMapping.ref(forStorageKey: s3Key, uid: journals.uid) else { throw MarkdownFile.invalid }
                let asset = try journals.files.mediaAsset(ref)
                try requireOwner(owner)
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: tmp) }
                try await journals.files.downloadFile(asset, to: tmp)
                try requireOwner(owner)
                try await contentCache.seed(plaintext: tmp, for: s3Key)
                guard let url = try await contentCache.cachedFileURL(for: s3Key, key: key) else { throw MediaUploaderError.noViewURL }
                try requireOwner(owner)
                return url
            }
            let remote = try await viewURL(for: s3Key)
            try requireOwner(owner)
            local = try await contentCache.fileURL(for: s3Key, from: remote, key: key)
        }
        try requireOwner(owner)
        return local
    }

    func removeRecording(s3Key: String) async throws {
        if let route = try await vaultRoute?(), let ref = route.ref(forStorageKey: s3Key) {
            try await route.delete(ref)
        } else {
            try await api.post(path: "/v1/media/remove-recording", body: ["s3Key": s3Key])
        }
        viewURLCache.removeValue(forKey: s3Key)
        try await contentCache.remove(s3Key: s3Key)
    }

    /// Clears decrypted plaintext from disk (call on sign-out).
    func purgeContentCache() async {
        await contentCache.purge()
    }

    func cacheLocalOriginal(_ fileURL: URL, for s3Key: String) async {
        try? await contentCache.seed(plaintext: fileURL, for: s3Key)
    }

    // MARK: - Helpers

    private func cachedViewURL(for s3Key: String) -> URL? {
        guard let cached = viewURLCache[s3Key], cached.expiresAt > Date() else { return nil }
        return cached.url
    }

    private func cacheViewURL(_ url: URL, for s3Key: String, expiresAt: Date) {
        viewURLCache[s3Key] = (url, expiresAt)
    }

    private static func defaultExtension(for kind: MediaKind) -> String {
        switch kind {
        case .image: return "jpg"
        case .video: return "mp4"
        case .audio: return "m4a"
        case .document: return "argodoc"
        }
    }

    /// Downscaled JPEG thumbnail (longest edge ≤ `maxEdge`) for an image file,
    /// or nil if the file isn't a decodable image. Uses ImageIO so the full
    /// image never fully decompresses into memory.
    nonisolated static func thumbnailData(from fileURL: URL, maxEdge: CGFloat) -> Data? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgThumb).jpegData(compressionQuality: 0.8)
    }

    /// Build a `MediaItem`, probing local metadata (dimensions, duration).
    static func mediaItem(s3Key: String, kind: MediaKind, fileURL: URL,
                          thumbnailS3Key: String? = nil) async -> MediaItem {
        var item = MediaItem(s3Key: s3Key, kind: kind, thumbnailS3Key: thumbnailS3Key)
        switch kind {
        case .image:
            if let image = UIImage(contentsOfFile: fileURL.path) {
                item.width = Int(image.size.width * image.scale)
                item.height = Int(image.size.height * image.scale)
            }
        case .document: break
        case .video, .audio:
            let asset = AVURLAsset(url: fileURL)
            if let duration = try? await asset.load(.duration) {
                let seconds = CMTimeGetSeconds(duration)
                if seconds.isFinite, seconds > 0 { item.durationSec = seconds }
            }
            if kind == .video,
               let track = try? await asset.loadTracks(withMediaType: .video).first,
               let (naturalSize, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let size = naturalSize.applying(transform)
                item.width = Int(abs(size.width))
                item.height = Int(abs(size.height))
            }
        }
        return item
    }
}
