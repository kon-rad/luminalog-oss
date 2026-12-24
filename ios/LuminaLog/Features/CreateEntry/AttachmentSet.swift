import AVFoundation
import Foundation
import ImageIO

// MARK: - Attachment values

/// A photo staged for upload (JPEG/HEIC data plus a display thumbnail).
struct PhotoAttachment: Identifiable, Equatable {
    let id: UUID
    let imageData: Data
    let thumbnail: PlatformImage?
    let pixelWidth: Int?
    let pixelHeight: Int?

    init(
        id: UUID = UUID(),
        imageData: Data,
        thumbnail: PlatformImage? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) {
        self.id = id
        self.imageData = imageData
        self.thumbnail = thumbnail
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    static func == (lhs: PhotoAttachment, rhs: PhotoAttachment) -> Bool {
        lhs.id == rhs.id
    }

    /// Build from picked image data, decoding once for size + thumbnail.
    static func make(from data: Data) async -> PhotoAttachment {
        guard let image = PlatformImage(data: data) else {
            return PhotoAttachment(imageData: data)
        }
        let dims = pixelDimensions(of: data)
        #if canImport(UIKit)
        let thumbnail = await image.byPreparingThumbnail(
            ofSize: CGSize(width: 240, height: 240)
        )
        return PhotoAttachment(
            imageData: data,
            thumbnail: thumbnail ?? image,
            pixelWidth: dims?.width ?? Int(image.size.width * image.scale),
            pixelHeight: dims?.height ?? Int(image.size.height * image.scale)
        )
        #else
        let thumbnail = Self.makeScaledThumbnail(from: data, maxDimension: 240) ?? image
        return PhotoAttachment(
            imageData: data,
            thumbnail: thumbnail,
            pixelWidth: dims?.width ?? Int(image.size.width),
            pixelHeight: dims?.height ?? Int(image.size.height)
        )
        #endif
    }

    private static func pixelDimensions(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    private static func makeScaledThumbnail(from data: Data, maxDimension: CGFloat) -> PlatformImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return PlatformImage.from(cgImage: cg)
    }

    /// Write the image data to a temporary file for upload.
    func writeToTemporaryFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(id.uuidString).jpg")
        try imageData.write(to: url)
        return url
    }

    /// Generate a JPEG thumbnail capped at `maxDimension` pixels on the
    /// longest side. Returns the original data unchanged when the image is
    /// already within the limit.
    func makeThumbnailData(maxDimension: CGFloat = 200) -> Data? {
        guard let image = PlatformImage(data: imageData) else { return nil }
        let dims = Self.pixelDimensions(of: imageData)
        let pixelWidth = CGFloat(dims?.width ?? Int(image.size.width))
        let pixelHeight = CGFloat(dims?.height ?? Int(image.size.height))
        let longestSide = max(pixelWidth, pixelHeight)
        guard longestSide > maxDimension else { return imageData }
        let scale = maxDimension / longestSide
        let thumbSize = CGSize(
            width: (pixelWidth * scale).rounded(),
            height: (pixelHeight * scale).rounded()
        )
        let thumb = image.platformResized(to: thumbSize)
        return thumb.platformJPEGData(compressionQuality: 0.7)
    }

    /// Write thumbnail data to a temporary file for upload.
    func writeThumbnailToTemporaryFile(data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(id.uuidString)_thumb.jpg")
        try data.write(to: url)
        return url
    }
}

/// A video staged for upload.
struct VideoAttachment: Identifiable, Equatable {
    let id: UUID
    let url: URL
    let thumbnail: PlatformImage?
    let durationSec: Double?

    init(id: UUID = UUID(), url: URL, thumbnail: PlatformImage? = nil, durationSec: Double? = nil) {
        self.id = id
        self.url = url
        self.thumbnail = thumbnail
        self.durationSec = durationSec
    }

    static func == (lhs: VideoAttachment, rhs: VideoAttachment) -> Bool {
        lhs.id == rhs.id
    }

    /// Build from a local video file, loading duration + a poster frame.
    static func make(from url: URL) async -> VideoAttachment {
        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration).seconds

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let cgImage = try? await generator.image(at: .zero).image

        return VideoAttachment(
            url: url,
            thumbnail: cgImage.map { PlatformImage.from(cgImage: $0) },
            durationSec: duration
        )
    }
}

/// A recorded voice memo staged for upload.
struct AudioAttachment: Identifiable, Equatable {
    let id: UUID
    let url: URL
    let durationSec: Double

    init(id: UUID = UUID(), url: URL, durationSec: Double) {
        self.id = id
        self.url = url
        self.durationSec = durationSec
    }
}

// MARK: - AttachmentSet

/// The staged attachments of a draft entry, with the entry-type rules.
///
/// Type rules (kept deliberately simple, the design doesn't spec mixing):
/// - video attached            → `.video` (one video max; adding it clears
///   photos, the view confirms first; blocked while recordings exist)
/// - photos attached, no video → `.image` (up to 20 photos)
/// - audio, no video/photos    → `.voice` (any number of recordings, kept in
///   the order they were made)
/// - nothing attached          → `.text`
/// - photos + audio            → never both. Recordings are irreplaceable, so
///   no rule ever drops one: photos/video are refused while recordings exist,
///   and recording is refused while photos/video exist. The only way a
///   recording leaves the set is `removeAudio(id:)`, which the view gates
///   behind a delete confirmation.
struct AttachmentSet: Equatable {

    static let maxPhotos = 20

    private(set) var photos: [PhotoAttachment] = []
    private(set) var video: VideoAttachment?
    private(set) var audios: [AudioAttachment] = []
    var handwritten = false

    var isEmpty: Bool { photos.isEmpty && video == nil && audios.isEmpty }

    /// The journal type this attachment set produces (rules above).
    var entryType: JournalType {
        if video != nil { return .video }
        if !photos.isEmpty { return handwritten ? .hand : .image }
        if !audios.isEmpty { return .voice }
        return .text
    }

    /// Recording is blocked while photos or a video are attached.
    var canRecordAudio: Bool { photos.isEmpty && video == nil }

    /// Photos and video are blocked while recordings exist, so attaching one
    /// can never silently delete a recording.
    var canAttachVisualMedia: Bool { audios.isEmpty }

    /// Whether attaching a video must be confirmed first (it would replace
    /// existing photos).
    var videoNeedsReplacementConfirm: Bool { !photos.isEmpty }

    static let visualMediaBlockedNotice =
        "Photo and video entries can't include voice recordings. Delete the recordings first."

    // MARK: Mutations (each returns an optional inline-notice message)

    @discardableResult
    mutating func addPhotos(_ newPhotos: [PhotoAttachment]) -> String? {
        guard video == nil else {
            return "Remove the video to attach photos."
        }
        guard canAttachVisualMedia else {
            return Self.visualMediaBlockedNotice
        }
        var notice: String?
        photos.append(contentsOf: newPhotos)
        if photos.count > Self.maxPhotos {
            photos = Array(photos.prefix(Self.maxPhotos))
            notice = "Up to \(Self.maxPhotos) photos per entry."
        }
        return notice
    }

    mutating func removePhoto(id: UUID) {
        photos.removeAll { $0.id == id }
    }

    /// Attach the (single) video, clearing photos. Refused (returns a notice)
    /// while recordings exist. The view is responsible for confirming when
    /// `videoNeedsReplacementConfirm`.
    @discardableResult
    mutating func setVideo(_ newVideo: VideoAttachment) -> String? {
        guard canAttachVisualMedia else {
            return Self.visualMediaBlockedNotice
        }
        photos = []
        video = newVideo
        return nil
    }

    mutating func removeVideo() {
        video = nil
    }

    /// Appends a voice recording after any existing ones. Returns a notice and
    /// drops the recording when photos/video take priority (rules above).
    @discardableResult
    mutating func addAudio(_ newAudio: AudioAttachment) -> String? {
        guard canRecordAudio else {
            return "Recording wasn't kept, photo and video entries don't include voice memos."
        }
        guard !audios.contains(where: { $0.id == newAudio.id }) else { return nil }
        audios.append(newAudio)
        return nil
    }

    mutating func removeAudio(id: UUID) {
        audios.removeAll { $0.id == id }
    }
}
