import XCTest
import CryptoKit
import AVFoundation
@testable import LuminaLog

final class MediaContentCacheTests: XCTestCase {

    private var tmpDir: URL!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcc-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    /// Writes `plaintext`, encrypts it with `key`, returns the ciphertext file URL.
    private func makeCiphertextFile(_ plaintext: Data, key: SymmetricKey) throws -> URL {
        let plain = tmpDir.appendingPathComponent("plain-\(UUID().uuidString).bin")
        try plaintext.write(to: plain)
        let cipher = tmpDir.appendingPathComponent("cipher-\(UUID().uuidString).bin")
        try MediaCipher(key: key).encryptFile(at: plain, to: cipher)
        return cipher
    }

    private func makeCache(serving source: URL) -> MediaContentCache {
        let cacheDir = tmpDir.appendingPathComponent("cache", isDirectory: true)
        let dir = tmpDir!
        return MediaContentCache(directory: cacheDir) { _ in
            // Simulate a download by copying the served file to a fresh temp file.
            let dest = dir.appendingPathComponent("dl-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: source, to: dest)
            return dest
        }
    }

    func testDecryptsCiphertextToPlaintextFile() async throws {
        let key = SymmetricKey(size: .bits256)
        let plaintext = Data("hello journal photo bytes".utf8)
        let cipher = try makeCiphertextFile(plaintext, key: key)
        let cache = makeCache(serving: cipher)

        let url = try await cache.fileURL(
            for: "users/u1/journals/j1/image-abc.jpg",
            from: URL(string: "https://example.com/x")!,
            key: key
        )

        XCTAssertEqual(try Data(contentsOf: url), plaintext)
        XCTAssertEqual(url.pathExtension, "jpg")
    }

    func testPassesPlaintextThroughWhenNoMagic() async throws {
        // Demo/legacy files are not "LLM1" — return them as-is even with a key.
        let key = SymmetricKey(size: .bits256)
        let plaintext = Data("raw plaintext, no magic".utf8)
        let plain = tmpDir.appendingPathComponent("raw.jpg")
        try plaintext.write(to: plain)
        let cache = makeCache(serving: plain)

        let url = try await cache.fileURL(
            for: "users/u1/journals/j1/image-def.jpg",
            from: URL(string: "https://example.com/x")!,
            key: key
        )

        XCTAssertEqual(try Data(contentsOf: url), plaintext)
    }

    func testReturnsCachedFileOnSecondCall() async throws {
        let key = SymmetricKey(size: .bits256)
        let cipher = try makeCiphertextFile(Data("cached".utf8), key: key)
        let cache = makeCache(serving: cipher)
        let s3Key = "users/u1/journals/j1/image-ghi.jpg"

        let first = try await cache.fileURL(for: s3Key, from: URL(string: "https://x")!, key: key)
        let second = try await cache.fileURL(for: s3Key, from: URL(string: "https://x")!, key: key)

        XCTAssertEqual(first, second)
    }

    func testPurgeRemovesCachedFiles() async throws {
        let key = SymmetricKey(size: .bits256)
        let cipher = try makeCiphertextFile(Data("purge me".utf8), key: key)
        let cache = makeCache(serving: cipher)
        let url = try await cache.fileURL(for: "users/u1/journals/j1/image-x.jpg",
                                          from: URL(string: "https://x")!, key: key)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        await cache.purge()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testSeedMakesFileURLResolveLocallyWithoutFetch() async throws {
        // A cache whose fetch would FAIL — proving seed() means no network is used.
        let cacheDir = tmpDir.appendingPathComponent("cache", isDirectory: true)
        let cache = MediaContentCache(directory: cacheDir) { _ in
            struct FetchCalled: Error {}
            throw FetchCalled()
        }
        let s3Key = "users/u1/journals/j1/audio-seed.m4a"
        let plaintext = Data("recorded audio bytes".utf8)
        let plain = tmpDir.appendingPathComponent("original.m4a")
        try plaintext.write(to: plain)

        try await cache.seed(plaintext: plain, for: s3Key)
        let url = try await cache.fileURL(for: s3Key,
                                          from: URL(string: "https://example.com/never")!,
                                          key: SymmetricKey(size: .bits256))

        XCTAssertEqual(try Data(contentsOf: url), plaintext)
        XCTAssertEqual(url.pathExtension, "m4a")
    }

    func testSeedIsIdempotentAndKeepsFirstBytes() async throws {
        let cacheDir = tmpDir.appendingPathComponent("cache2", isDirectory: true)
        let cache = MediaContentCache(directory: cacheDir) { _ in
            struct FetchCalled: Error {}
            throw FetchCalled()
        }
        let s3Key = "users/u1/journals/j1/audio-idem.m4a"
        let first = tmpDir.appendingPathComponent("first.m4a")
        let second = tmpDir.appendingPathComponent("second.m4a")
        try Data("first".utf8).write(to: first)
        try Data("second-different".utf8).write(to: second)

        try await cache.seed(plaintext: first, for: s3Key)
        try await cache.seed(plaintext: second, for: s3Key)  // must NOT overwrite
        let url = try await cache.fileURL(for: s3Key,
                                          from: URL(string: "https://example.com/never")!,
                                          key: nil)

        XCTAssertEqual(try Data(contentsOf: url), Data("first".utf8))
    }

    private func opaqueKey(_ id: String) -> String {
        "users/u1/vault/objects/ab/\(id)"
    }

    private func oldCacheURL(for key: String) throws -> URL {
        let directory = tmpDir.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash)
    }

    private func bmff(_ brand: String) -> Data {
        Data([0, 0, 0, 20]) + Data("ftyp\(brand)".utf8) + Data([0, 0, 0, 0])
    }

    func testOpaqueEncryptedMediaGetsExtensionFromPlaintext() async throws {
        let formats: [(Data, String)] = [
            (DocumentFile.magic + Data("notes.pdf".utf8), "argodoc"),
            (bmff("M4A "), "m4a"), (bmff("mp42"), "mp4"), (bmff("qt  "), "mov"),
            (Data([0xff, 0xd8, 0xff, 0xe0]), "jpg"),
            (Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), "png"),
            (bmff("heic"), "heic"), (Data("RIFF0000WEBP".utf8), "webp")
        ]
        let key = SymmetricKey(size: .bits256)
        for (bytes, ext) in formats {
            let cipher = try makeCiphertextFile(bytes, key: key)
            let cache = makeCache(serving: cipher)
            let url = try await cache.fileURL(for: opaqueKey(ext), from: URL(string: "https://example.com")!, key: key)
            XCTAssertEqual(url.pathExtension, ext)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testMigratesExistingOpaqueMediaWithoutNetwork() async throws {
        let cache = MediaContentCache(directory: tmpDir.appendingPathComponent("cache")) { _ in
            XCTFail("Cached media should not fetch again")
            throw URLError(.notConnectedToInternet)
        }
        for (bytes, ext) in [(bmff("M4A "), "m4a"), (bmff("mp42"), "mp4"), (Data([0xff, 0xd8, 0xff]), "jpg")] {
            let s3Key = opaqueKey(ext)
            let old = try oldCacheURL(for: s3Key)
            try bytes.write(to: old)
            let found = try await cache.cachedFileURL(for: s3Key, key: nil)
            let url = try XCTUnwrap(found)
            XCTAssertEqual(url.pathExtension, ext)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
            try await cache.remove(s3Key: s3Key)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testSeedOpaqueAudioBeforeUpload() async throws {
        let cache = MediaContentCache(directory: tmpDir.appendingPathComponent("cache")) { _ in
            XCTFail("Seeded media should not fetch")
            throw URLError(.notConnectedToInternet)
        }
        let original = tmpDir.appendingPathComponent("recording.m4a")
        try bmff("M4A ").write(to: original)
        let s3Key = opaqueKey("seed")
        try await cache.seed(plaintext: original, for: s3Key)
        let found = try await cache.cachedFileURL(for: s3Key, key: nil)
        XCTAssertEqual(found?.pathExtension, "m4a")
    }

    func testRepairsCachedS3ErrorAndFetchesRealMedia() async throws {
        let s3Key = opaqueKey("missing")
        let old = try oldCacheURL(for: s3Key)
        try Data("<?xml version=\"1.0\"?><Error><Code>NoSuchKey</Code></Error>".utf8).write(to: old)
        let key = SymmetricKey(size: .bits256)
        let bytes = bmff("M4A ")
        let cache = makeCache(serving: try makeCiphertextFile(bytes, key: key))
        let url = try await cache.fileURL(for: s3Key, from: URL(string: "https://example.com")!, key: key)
        XCTAssertEqual(url.pathExtension, "m4a")
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    }

    func testRejectsErrorPayloadAndUnsuccessfulHTTPResponse() async throws {
        let bad = tmpDir.appendingPathComponent("response.xml")
        try Data("<Error><Code>NoSuchKey</Code></Error>".utf8).write(to: bad)
        let cache = makeCache(serving: bad)
        let url = URL(string: "https://example.com")!
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
        XCTAssertThrowsError(try MediaContentCache.validateHTTPResponse(response))
        do {
            _ = try await cache.fileURL(for: opaqueKey("bad"), from: url, key: nil)
            XCTFail("Error response was admitted to media cache")
        } catch MediaCacheError.invalidMedia {}
        let cached = try await cache.cachedFileURL(for: opaqueKey("bad"), key: nil)
        XCTAssertNil(cached)
    }

    func testEncryptedMediaRequiresKeyAndExistingCiphertextCanRecover() async throws {
        let key = SymmetricKey(size: .bits256)
        let bytes = bmff("M4A ")
        let cipher = try makeCiphertextFile(bytes, key: key)
        let cache = makeCache(serving: cipher)
        let s3Key = opaqueKey("cipher")
        do {
            _ = try await cache.fileURL(for: s3Key, from: URL(string: "https://example.com")!, key: nil)
            XCTFail("Ciphertext was admitted to plaintext cache")
        } catch MediaCacheError.keyUnavailable {}
        let absent = try await cache.cachedFileURL(for: s3Key, key: nil)
        XCTAssertNil(absent)
        let old = try oldCacheURL(for: s3Key)
        try FileManager.default.copyItem(at: cipher, to: old)
        let found = try await cache.cachedFileURL(for: s3Key, key: key)
        let url = try XCTUnwrap(found)
        XCTAssertEqual(url.pathExtension, "m4a")
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    }


    func testMigratedRecordingIsPlayableByAVFoundation() async throws {
        let source = tmpDir.appendingPathComponent("fixture.m4a")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_410))
        buffer.frameLength = 4_410
        if let channel = buffer.floatChannelData?[0] {
            for index in 0..<Int(buffer.frameLength) { channel[index] = 0 }
        }
        do {
            let file = try AVAudioFile(forWriting: source, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000
            ])
            try file.write(from: buffer)
        }
        let s3Key = opaqueKey("playable")
        let old = try oldCacheURL(for: s3Key)
        try FileManager.default.copyItem(at: source, to: old)
        let cache = makeCache(serving: source)
        let found = try await cache.cachedFileURL(for: s3Key, key: nil)
        let url = try XCTUnwrap(found)
        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(playable)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertFalse(url.pathExtension.isEmpty)
    }

}
