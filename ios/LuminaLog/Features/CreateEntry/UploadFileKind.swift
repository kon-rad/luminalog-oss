import AVFoundation
import UniformTypeIdentifiers

enum UploadFileKind {
    case audio, video, image, document, unsupported

    // Files providers can expose Voice Memos as generic data until access is granted.
    static let allowedContentTypes: [UTType] = [.data]
    static let documentExtensions: Set<String> = [
        "pdf", "txt", "md", "rtf", "doc", "docx", "ppt", "pptx", "xls", "xlsx",
        "csv", "pages", "numbers", "key", "odt", "ods", "odp", "epub"
    ]

    static func classify(_ type: UTType?, extension ext: String = "") -> UploadFileKind {
        let suffix = ext.lowercased()
        if ["m4a", "m4b", "mp3", "mp2", "aac", "wav", "wave", "aif", "aiff", "aifc",
            "caf", "flac", "alac", "ogg", "oga", "opus", "amr", "wma"].contains(suffix) { return .audio }
        if documentExtensions.contains(suffix) || (suffix.isEmpty && type == .pdf) { return .document }
        for candidate in [UTType(filenameExtension: suffix), type].compactMap({ $0 }) {
            if candidate.conforms(to: .audio) { return .audio }
            if candidate.conforms(to: .image) { return .image }
            if candidate.conforms(to: .movie) || candidate.conforms(to: .audiovisualContent) { return .video }
        }
        return .unsupported
    }

    static func stage(_ source: URL) throws -> (UploadFileKind, URL) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let type = try? source.resourceValues(forKeys: [.contentTypeKey]).contentType
        let kind = classify(type, extension: source.pathExtension)
        guard kind != .unsupported else { throw CocoaError(.fileReadUnsupportedScheme) }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(kind == .document ? "argodoc" : source.pathExtension.lowercased())
        var error: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &error) { url in
            result = Result {
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw CocoaError(.fileReadUnknown)
                }
                if kind == .document {
                    let name = source.lastPathComponent + (source.pathExtension.isEmpty ? ".pdf" : "")
                    try DocumentFile.pack(url, name: name, to: target)
                } else {
                    try FileManager.default.copyItem(at: url, to: target)
                }
            }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        try result.get()
        return (kind, target)
    }

    /// Drafts, playback and speech share the recorder's M4A contract.
    static func voiceClip(_ url: URL, displayName: String? = nil) async throws -> AudioAttachment {
        let asset = AVURLAsset(url: url)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else { throw MediaCacheError.invalidMedia }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw MediaCacheError.invalidMedia }
        if url.pathExtension.lowercased() == "m4a", try await asset.load(.isPlayable) {
            return AudioAttachment(url: url, durationSec: duration, displayName: displayName)
        }
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)
        else { throw MediaCacheError.invalidMedia }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        exporter.outputURL = dest
        exporter.outputFileType = .m4a
        await exporter.export()
        guard exporter.status == .completed else {
            try? FileManager.default.removeItem(at: dest)
            throw MediaCacheError.invalidMedia
        }
        return AudioAttachment(url: dest, durationSec: duration, displayName: displayName)
    }
}

/// Keep the filename inside the encrypted attachment, even with opaque object keys.
enum DocumentFile {
    static let magic = Data("ARGODOC1".utf8)

    static func pack(_ source: URL, name: String, to destination: URL) throws {
        var header = magic
        header.append(contentsOf: name.utf8)
        header.append(0)
        try header.write(to: destination)
        do { try append(source, offset: 0, to: destination) }
        catch { try? FileManager.default.removeItem(at: destination); throw error }
    }

    static func unpack(_ source: URL) throws -> URL {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let header = try input.read(upToCount: 1024) ?? Data()
        guard header.starts(with: magic), let end = header.firstIndex(of: 0),
              let name = String(data: header[magic.count..<end], encoding: .utf8),
              !name.contains("/"), !name.contains("\\"),
              UploadFileKind.documentExtensions.contains((name as NSString).pathExtension.lowercased())
        else { throw MediaCacheError.invalidMedia }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let dest = dir.appendingPathComponent(name)
        do {
            try Data().write(to: dest)
            try append(source, offset: UInt64(end + 1), to: dest)
            return dest
        } catch { try? FileManager.default.removeItem(at: dir); throw error }
    }

    private static func append(_ source: URL, offset: UInt64, to destination: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try input.seek(toOffset: offset)
        try output.seekToEnd()
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
    }
}
