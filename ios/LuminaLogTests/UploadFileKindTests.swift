import AVFoundation
import UniformTypeIdentifiers
import XCTest
@testable import LuminaLog

final class UploadFileKindTests: XCTestCase {
    func testAudioTypesClassifyAsAudio() {
        XCTAssertEqual(UploadFileKind.classify(.mpeg4Audio), .audio)
        XCTAssertEqual(UploadFileKind.classify(.mp3), .audio)
        XCTAssertEqual(UploadFileKind.classify(.wav), .audio)
    }

    func testVideoTypesClassifyAsVideo() {
        XCTAssertEqual(UploadFileKind.classify(.mpeg4Movie), .video)
        XCTAssertEqual(UploadFileKind.classify(.quickTimeMovie), .video)
    }

    func testImageTypesClassifyAsImage() {
        XCTAssertEqual(UploadFileKind.classify(.jpeg), .image)
        XCTAssertEqual(UploadFileKind.classify(.png), .image)
        XCTAssertEqual(UploadFileKind.classify(.heic), .image)
    }

    func testProviderFallback() {
        XCTAssertEqual(UploadFileKind.classify(.pdf), .document)
        XCTAssertEqual(UploadFileKind.classify(nil), .unsupported)
        XCTAssertEqual(UploadFileKind.classify(.movie, extension: "M4A"), .audio)
        XCTAssertEqual(UploadFileKind.classify(nil, extension: "m4a"), .audio)
        XCTAssertEqual(UploadFileKind.classify(.data, extension: "flac"), .audio)
        XCTAssertTrue(UploadFileKind.allowedContentTypes.contains(.data))
    }

    func testDocumentRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data("sample".utf8)
        try bytes.write(to: url)
        let (kind, staged) = try UploadFileKind.stage(url)
        defer { try? FileManager.default.removeItem(at: staged) }
        XCTAssertEqual(kind, .document)
        let result = try DocumentFile.unpack(staged)
        defer { try? FileManager.default.removeItem(at: result.deletingLastPathComponent()) }
        XCTAssertEqual(result.lastPathComponent, url.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: result), bytes)
    }

    func testWavConversionAndM4AReimport() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
        buffer.frameLength = 44100
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let clip = try await UploadFileKind.voiceClip(url)
        defer { try? FileManager.default.removeItem(at: clip.url) }
        let (kind, staged) = try UploadFileKind.stage(clip.url)
        defer { try? FileManager.default.removeItem(at: staged) }
        XCTAssertEqual(kind, .audio)
        let memo = try await UploadFileKind.voiceClip(staged)
        XCTAssertEqual(memo.url, staged)
        XCTAssertEqual(memo.durationSec, 1, accuracy: 0.1)
    }
}
