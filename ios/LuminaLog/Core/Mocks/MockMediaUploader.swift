import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// `MediaUploader` for demo mode: "uploads" by copying the file into the
/// app's Documents directory and uses the local path as the s3Key.
@MainActor
final class MockMediaUploader: MediaUploader {

    private let directory: URL

    init() {
        let documents = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
        directory = documents.appendingPathComponent("DemoMedia", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func upload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> MediaItem {
        let ext = fileURL.pathExtension.isEmpty ? "bin" : fileURL.pathExtension
        let fileName = "\(journalId)-\(UUID().uuidString).\(ext)"
        let destination = directory.appendingPathComponent(fileName)
        try FileManager.default.copyItem(at: fileURL, to: destination)
        // The s3Key is the path relative to Documents, so viewURL can resolve
        // it across launches (the Documents path changes between runs).
        return MediaItem(s3Key: "DemoMedia/\(fileName)", kind: kind)
    }

    func prepareUpload(fileURL: URL, kind: MediaKind, journalId: String) async throws -> PreparedUpload {
        // Stage a ciphertext-like temp file with some bytes so the upload path
        // (and any size probe) has a real file to work with.
        let encryptedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try Data([0x00, 0x01, 0x02]).write(to: encryptedURL)
        let s3Key = "mock/\(kind.rawValue)/\(UUID().uuidString)"
        let item = MediaItem(s3Key: s3Key, kind: kind)
        return PreparedUpload(encryptedFileURL: encryptedURL, s3Key: s3Key, mediaItem: item)
    }

    func presignUpload(s3Key: String?, kind: MediaKind, ext: String, bytes: Int,
                       journalId: String) async throws -> (s3Key: String, url: URL) {
        let key = s3Key ?? "mock/\(kind.rawValue)/\(UUID().uuidString)"
        return (key, URL(fileURLWithPath: "/dev/null"))
    }

    func viewURL(for s3Key: String) async throws -> URL {
        let documents = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent(s3Key)
    }

    func localFileURL(for s3Key: String) async throws -> URL {
        // Demo media is stored as plaintext local files; no decryption needed.
        let url = try await viewURL(for: s3Key)
        if s3Key.hasPrefix("demo/hand-page-"), !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let page = s3Key.replacingOccurrences(of: "demo/hand-page-", with: "")
                .replacingOccurrences(of: ".jpg", with: "")
            #if canImport(UIKit)
            let image = UIGraphicsImageRenderer(size: CGSize(width: 360, height: 480)).image { context in
                UIColor(red: 0.97, green: 0.94, blue: 0.85, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 360, height: 480))
                let text = "Page \(page)\n\nGarden notes\n\n• Water seedlings\n• Check the basil"
                text.draw(in: CGRect(x: 32, y: 50, width: 296, height: 390), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 24), .foregroundColor: UIColor.darkGray
                ])
            }
            try image.jpegData(compressionQuality: 0.8)?.write(to: url)
            #elseif canImport(AppKit)
            let image = NSImage(size: NSSize(width: 360, height: 480))
            image.lockFocus()
            NSColor(red: 0.97, green: 0.94, blue: 0.85, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 360, height: 480).fill()
            let text = "Page \(page)\n\nGarden notes\n\n• Water seedlings\n• Check the basil"
            text.draw(in: NSRect(x: 32, y: 40, width: 296, height: 390), withAttributes: [
                .font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.darkGray
            ])
            image.unlockFocus()
            try image.platformJPEGData(compressionQuality: 0.8)?.write(to: url)
            #endif
        }
        return url
    }
}
