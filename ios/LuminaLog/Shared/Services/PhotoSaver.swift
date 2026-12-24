import Foundation
#if canImport(UIKit)
import UIKit
import Photos
#elseif canImport(AppKit)
import AppKit
import UniformTypeIdentifiers
#endif

enum PhotoSaveResult { case saved, denied, failed }

/// On iOS, saves a rendered image into the user's photo library using add-only
/// authorization. On macOS, presents an `NSSavePanel` so no extra Photos Library
/// sandbox entitlement is required.
enum PhotoSaver {
    @MainActor
    static func save(_ image: PlatformImage) async -> PhotoSaveResult {
        #if canImport(UIKit)
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return .denied }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            return .saved
        } catch {
            return .failed
        }
        #elseif canImport(AppKit)
        guard let pngData = image.platformPNGData() else { return .failed }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "Argo-Card.png"
        panel.canCreateDirectories = true
        let response = panel.runModal()
        guard response == .OK, let url = panel.url else { return .denied }
        do {
            try pngData.write(to: url, options: .atomic)
            return .saved
        } catch {
            return .failed
        }
        #endif
    }
}
