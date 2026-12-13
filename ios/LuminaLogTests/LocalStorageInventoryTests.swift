import XCTest
@testable import LuminaLog

final class LocalStorageInventoryTests: XCTestCase {

    private var root: URL!
    private var protected: Set<String> = []
    private var clock = Date()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func inventory() -> LocalStorageInventory {
        let keep = protected
        let now = clock
        return LocalStorageInventory(
            applicationSupport: root.appendingPathComponent("support"),
            caches: root.appendingPathComponent("caches"),
            temporary: root.appendingPathComponent("tmp"),
            protectedUploads: { keep },
            now: { now }
        )
    }

    @discardableResult
    private func write(_ path: String, bytes: Int, modified: Date? = nil) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return url
    }

    private func bytes(_ category: LocalStorageInventory.Category) -> Int64 {
        inventory().items().first { $0.category == category }!.bytes
    }

    func testEachKindIsMeasuredFromItsOwnFolder() throws {
        try write("support/ArgoSpeech/Profiles/abc/history/audio/one", bytes: 100)
        try write("support/ArgoSpeech/Profiles/abc/history/history.sqlite", bytes: 7)
        try write("support/PendingUploads/u1", bytes: 20)
        try write("caches/media/m1.m4a", bytes: 30)
        try write("support/LocalModels/qwen/model.safetensors", bytes: 40)
        try write("support/FluidAudio/Models/parakeet/weight.bin", bytes: 50)

        XCTAssertEqual(bytes(.speechHistoryAudio), 107)
        XCTAssertEqual(bytes(.pendingUploads), 20)
        XCTAssertEqual(bytes(.mediaCache), 30)
        XCTAssertEqual(bytes(.localChatModel), 40)
        XCTAssertEqual(bytes(.speechModels), 50)
    }

    func testAnUploadStillInProgressIsNeitherCountedNorDeleted() throws {
        let live = try write("support/PendingUploads/live", bytes: 10)
        let done = try write("support/PendingUploads/done", bytes: 20)
        protected = ["live"]

        XCTAssertEqual(bytes(.pendingUploads), 20)
        XCTAssertEqual(inventory().delete(.pendingUploads), 20)
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: done.path))
    }

    func testRecentTemporaryFilesAreLeftAlone() throws {
        let old = try write("tmp/old", bytes: 10, modified: clock.addingTimeInterval(-3_600))
        let fresh = try write("tmp/fresh", bytes: 20, modified: clock.addingTimeInterval(-60))

        XCTAssertEqual(bytes(.temporaryFiles), 10)
        inventory().delete(.temporaryFiles)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testDeleteAllKeepsSpeechModelsAndClearsSpeechHistory() throws {
        try write("support/ArgoSpeech/Profiles/abc/history/audio/one", bytes: 100)
        let database = try write("support/ArgoSpeech/Profiles/abc/history/history.sqlite", bytes: 7)
        try write("caches/media/m1.m4a", bytes: 30)
        try write("support/LocalModels/qwen/model.safetensors", bytes: 40)
        let model = try write("support/FluidAudio/Models/parakeet/weight.bin", bytes: 50)

        XCTAssertEqual(inventory().deleteAllUnneeded(), 177)
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        XCTAssertEqual(bytes(.mediaCache), 0)
    }

    func testRetiredDataIsOnlyHistoryAudioAndTheChatModel() throws {
        try write("support/ArgoSpeech/Profiles/abc/history/audio/one", bytes: 100)
        try write("support/LocalModels/qwen/model.safetensors", bytes: 40)
        let cached = try write("caches/media/m1.m4a", bytes: 30)

        XCTAssertEqual(inventory().purgeRetired(), 140)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached.path))
    }

    func testSpeechHistoryCanNoLongerBeTurnedOn() throws {
        XCTAssertFalse(SpeechRetentionPolicy(transcripts: true, audio: true).audio)
        XCTAssertFalse(SpeechRetentionPolicy(transcripts: true, audio: true).transcripts)
        let saved = Data(#"{"transcripts":true,"audio":true}"#.utf8)
        let policy = try JSONDecoder().decode(SpeechRetentionPolicy.self, from: saved)
        XCTAssertFalse(policy.transcripts)
        XCTAssertFalse(policy.audio)
    }
}
