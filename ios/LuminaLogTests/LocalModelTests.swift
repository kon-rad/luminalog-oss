import CryptoKit
import XCTest
@testable import LuminaLog

final class LocalModelTests: XCTestCase {
    func testRealDownloaderCompletesConsecutiveArtifacts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloader = PublicModelAssetDownloader()
        let model = try LocalModelCatalog.curated.model(id: "lfm2.5-2.6b-4bit")
        for artifact in model.artifacts.prefix(2) {
            let destination = directory.appendingPathComponent(artifact.filename)
            try await downloader.download(from: model.assetURL(for: artifact), to: destination) { _ in }
            XCTAssertEqual(try Data(contentsOf: destination).count, Int(artifact.byteCount))
        }
    }

    func testRealDownloaderCancellationCompletes() async throws {
        let downloader = PublicModelAssetDownloader()
        let model = try LocalModelCatalog.curated.model(id: "lfm2.5-2.6b-4bit")
        let artifact = try XCTUnwrap(model.artifacts.last)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        let task = Task {
            try await downloader.download(from: model.assetURL(for: artifact), to: destination) { _ in }
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("A cancelled download must not succeed")
        } catch is CancellationError {
            // Cancellation must complete even if URLSession never calls its delegate.
        }
    }

    @MainActor
    func testSelectionDefaultsToHostedAndIsAccountScoped() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.store.install(modelID: fixture.model.id)
        let manager = fixture.manager()
        await manager.setAccount("alice")

        XCTAssertEqual(manager.selection, .hosted)
        XCTAssertThrowsError(try manager.select(.local(modelID: "unknown"))) {
            XCTAssertEqual($0 as? LocalModelError, .unknownModel)
        }
        try manager.select(.local(modelID: fixture.model.id))
        XCTAssertEqual(manager.selection, .local(modelID: fixture.model.id))

        await manager.setAccount("bob")
        XCTAssertEqual(manager.selection, .hosted)
        XCTAssertEqual(manager.state(for: fixture.model.id), .installed)
        await manager.setAccount("alice")
        XCTAssertEqual(manager.selection, .local(modelID: fixture.model.id))
        await manager.setAccount(nil)
        XCTAssertEqual(manager.selection, .hosted)
        XCTAssertThrowsError(try manager.select(.local(modelID: fixture.model.id))) {
            XCTAssertEqual($0 as? LocalModelError, .signedOut)
        }
    }

    @MainActor
    func testRestoresRemovedModelPreferenceWithoutSelectingHosted() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.store.install(modelID: fixture.model.id)
        let original = fixture.manager()
        await original.setAccount("alice")
        try original.select(.local(modelID: fixture.model.id))

        let updated = fixture.manager(catalog: .init(models: [fixture.secondModel]))
        await updated.setAccount("alice")
        XCTAssertEqual(updated.selection, .local(modelID: fixture.model.id))
        XCTAssertThrowsError(try updated.requirePrepared(modelID: fixture.model.id, workload: .text)) {
            XCTAssertEqual($0 as? LocalModelError, .unknownModel)
        }
        try updated.select(.hosted)
        let reopened = fixture.manager(catalog: .init(models: [fixture.secondModel]))
        await reopened.setAccount("alice")
        XCTAssertEqual(reopened.selection, .hosted)
    }

    func testCuratedCatalogAndVoiceEligibility() throws {
        let catalog = LocalModelCatalog.curated
        XCTAssertEqual(catalog.models.map(\.downloadBytes), [328_259_073, 979_513_507, 1_535_534_188, 1_747_313_593])
        XCTAssertThrowsError(try catalog.model(id: "another/repo")) {
            XCTAssertEqual($0 as? LocalModelError, .unknownModel)
        }

        let phone = LocalModelDevice(supportsInference: true, memoryBytes: 6_000_000_000)
        let small = try XCTUnwrap(catalog.model(id: "qwen3-0.6b-4bit"))
        let qwen17 = try XCTUnwrap(catalog.model(id: "qwen3-1.7b-4bit"))
        let lfm26 = try XCTUnwrap(catalog.model(id: "lfm2.5-2.6b-4bit"))
        let smollm = try XCTUnwrap(catalog.model(id: "smollm3-3b-4bit"))
        XCTAssertEqual(phone.recommendedModel(in: catalog, for: .text), smollm)
        XCTAssertEqual(phone.recommendedModel(in: catalog, for: .voice), small)
        XCTAssertNil(phone.inferenceIssue(for: lfm26, workload: .text))
        XCTAssertNil(phone.inferenceIssue(for: lfm26, workload: .voice))
        let belowLFMVoiceGate = LocalModelDevice(supportsInference: true, memoryBytes: 5_499_999_999)
        XCTAssertEqual(belowLFMVoiceGate.inferenceIssue(for: lfm26, workload: .voice), .insufficientMemory)
        XCTAssertEqual(phone.inferenceIssue(for: qwen17, workload: .text), .insufficientMemory)
        XCTAssertEqual(phone.inferenceIssue(for: smollm, workload: .voice), .insufficientMemory)
        let simulator = LocalModelDevice(supportsInference: false, memoryBytes: .max)
        XCTAssertEqual(simulator.inferenceIssue(for: small, workload: .text), .deviceUnavailable)
    }

    func testInstallChecksSizeAndHashAndKeepsOtherInstalledModel() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        let first = try await fixture.store.install(modelID: fixture.model.id)
        XCTAssertEqual(try Data(contentsOf: first.appendingPathComponent("config.json")), fixture.data)
        let downloads = await fixture.transport.requests()
        XCTAssertEqual(downloads, [fixture.model.assetURL(for: fixture.model.artifacts[0])])
        XCTAssertEqual(downloads.first?.absoluteString, "https://huggingface.co/owner/small/resolve/first/config.json")

        for badData in [Data("short".utf8), Data(repeating: 1, count: fixture.data.count)] {
            await fixture.transport.setData(badData)
            do {
                _ = try await fixture.store.install(modelID: fixture.secondModel.id)
                XCTFail("Invalid assets were installed")
            } catch {
                XCTAssertEqual(error as? LocalModelError, .integrityCheckFailed)
            }
            let second = try await fixture.store.installedDirectory(modelID: fixture.secondModel.id)
            let preserved = try await fixture.store.installedDirectory(modelID: fixture.model.id)
            XCTAssertNil(second)
            XCTAssertEqual(preserved, first)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
                .contains { $0.hasPrefix(".staging-") })
        }
        await fixture.transport.setData(fixture.data)
        _ = try await fixture.store.install(modelID: fixture.secondModel.id)
        let ready = try await fixture.store.installedDirectory(modelID: fixture.secondModel.id)
        XCTAssertNotNil(ready)
    }

    func testFailedRevisionUpdatePreservesPreviousVerifiedFiles() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        let previous = try await fixture.store.install(modelID: fixture.model.id)
        let other = try await fixture.store.install(modelID: fixture.secondModel.id)
        let updateStore = fixture.updateStore()
        let abandoned = fixture.root.appendingPathComponent(".staging-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false)
        await fixture.transport.setData(Data())
        do {
            _ = try await updateStore.install(modelID: fixture.model.id)
            XCTFail("Invalid revision was installed")
        } catch {
            XCTAssertEqual(error as? LocalModelError, .integrityCheckFailed)
        }
        let ready = try await fixture.store.installedDirectory(modelID: fixture.model.id)
        XCTAssertEqual(ready, previous)
        XCTAssertEqual(try Data(contentsOf: previous.appendingPathComponent("config.json")), fixture.data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))

        try await updateStore.remove(modelID: fixture.model.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        let otherReady = try await updateStore.installedDirectory(modelID: fixture.secondModel.id)
        XCTAssertEqual(otherReady, other)
    }

    func testSuccessfulRevisionUpdateReclaimsOnlySupersededModelFiles() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        let previous = try await fixture.store.install(modelID: fixture.model.id)
        let other = try await fixture.store.install(modelID: fixture.secondModel.id)
        let updateStore = fixture.updateStore()

        let current = try await updateStore.install(modelID: fixture.model.id)
        XCTAssertNotEqual(current, previous)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path))
        let ready = try await updateStore.installedDirectory(modelID: fixture.model.id)
        XCTAssertEqual(ready, current)

        try await updateStore.remove(modelID: fixture.model.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: current.path))
        let otherReady = try await updateStore.installedDirectory(modelID: fixture.secondModel.id)
        XCTAssertEqual(otherReady, other)
    }

    @MainActor
    func testRefreshReclaimsAbandonedStagingBeforeCheckingEligibility() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        let abandoned = fixture.root.appendingPathComponent(".staging-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try fixture.data.write(to: abandoned.appendingPathComponent("config.json"))
        let manager = fixture.manager(freeBytes: { FileManager.default.fileExists(atPath: abandoned.path) ? 0 : .max })
        XCTAssertEqual(manager.eligibility(for: fixture.model.id, workload: .text).downloadIssue, .insufficientStorage)
        await manager.refreshInstalled()
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertNil(manager.eligibility(for: fixture.model.id, workload: .text).downloadIssue)
    }

    @MainActor
    func testRefreshDuringDownloadPreservesActiveStaging() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.manager()
        let started = expectation(description: "download owns staging")
        await fixture.transport.suspendNextDownload(onStart: started)
        let download = manager.download(modelID: fixture.model.id)
        await fulfillment(of: [started], timeout: 2)
        let staging = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
            .first { $0.hasPrefix(".staging-") })
        await manager.refreshInstalled()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(staging).path))
        manager.cancelDownload(modelID: fixture.model.id)
        await download?.value
    }

    @MainActor
    func testCancelledDownloadCanRetryAndReportsActualInstallation() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        let manager = fixture.manager()
        await manager.setAccount("alice")
        XCTAssertThrowsError(try manager.requirePrepared(modelID: fixture.model.id, workload: .text)) {
            XCTAssertEqual($0 as? LocalModelError, .notInstalled)
        }

        let didStart = expectation(description: "started downloading")
        await fixture.transport.suspendNextDownload(onStart: didStart)
        let downloading = manager.download(modelID: fixture.model.id)
        await fulfillment(of: [didStart], timeout: 2)
        manager.cancelDownload(modelID: fixture.model.id)
        await downloading?.value
        XCTAssertEqual(manager.state(for: fixture.model.id), .cancelled)

        let retry = manager.download(modelID: fixture.model.id)
        await retry?.value
        XCTAssertEqual(manager.state(for: fixture.model.id), .installed)
        XCTAssertNoThrow(try manager.requirePrepared(modelID: fixture.model.id, workload: .text))
    }
}

struct ModelFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "LocalModelTests." + UUID().uuidString
    let data = Data("test model asset".utf8)
    let model: LocalModelDescriptor
    let secondModel: LocalModelDescriptor
    let catalog: LocalModelCatalog
    fileprivate let transport: FixtureDownload
    let store: LocalModelAssetStore

    init() throws {
        let artifact = LocalModelArtifact(
            filename: "config.json",
            byteCount: Int64(data.count),
            sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        )
        model = .init(
            id: "small", title: "Small", repository: "owner/small", revision: "first",
            artifacts: [artifact], minimumTextMemoryBytes: 10, minimumVoiceMemoryBytes: 20
        )
        secondModel = .init(
            id: "small-large", title: "Large", repository: "owner/large", revision: "second",
            artifacts: [artifact], minimumTextMemoryBytes: 40, minimumVoiceMemoryBytes: 60
        )
        catalog = LocalModelCatalog(models: [model, secondModel])
        transport = FixtureDownload(data: data)
        store = LocalModelAssetStore(root: root, catalog: catalog, downloader: transport, freeBytes: { .max })
    }

    @MainActor
    func manager(catalog: LocalModelCatalog? = nil, freeBytes: @escaping @Sendable () -> Int64? = { .max }) -> LocalModelManager {
        let activeCatalog = catalog ?? self.catalog
        return LocalModelManager(
            catalog: activeCatalog, assets: assetStore(catalog: activeCatalog, freeBytes: freeBytes), generator: UnusedGenerator(),
            device: .init(supportsInference: true, memoryBytes: 100),
            defaults: UserDefaults(suiteName: suite)!
        )
    }

    func updateStore() -> LocalModelAssetStore {
        let updated = LocalModelDescriptor(
            id: model.id, title: model.title, repository: model.repository,
            revision: "updated", artifacts: model.artifacts,
            minimumTextMemoryBytes: model.minimumTextMemoryBytes,
            minimumVoiceMemoryBytes: model.minimumVoiceMemoryBytes
        )
        return assetStore(catalog: .init(models: [updated, secondModel]))
    }

    private func assetStore(catalog: LocalModelCatalog, freeBytes: @escaping @Sendable () -> Int64? = { .max }) -> LocalModelAssetStore {
        LocalModelAssetStore(root: root, catalog: catalog, downloader: transport, freeBytes: freeBytes)
    }

    func cleanUp() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

private actor FixtureDownload: LocalModelAssetDownloading {
    private var data: Data
    private var urls: [URL] = []
    private var didStart: XCTestExpectation?

    init(data: Data) { self.data = data }

    func requests() -> [URL] { urls }
    func setData(_ data: Data) { self.data = data }
    func suspendNextDownload(onStart: XCTestExpectation) { didStart = onStart }

    func download(
        from url: URL, to file: URL, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        urls.append(url)
        if let didStart {
            self.didStart = nil
            didStart.fulfill()
            try await Task.sleep(for: .seconds(60))
        }
        try data.write(to: file)
        progress(Int64(data.count))
    }
}

private struct UnusedGenerator: LocalTextGenerating {
    func generate(
        modelID: String, messages: [LocalChatMessage], maximumTokens: Int
    ) async throws -> AsyncThrowingStream<String, Error> {
        throw LocalModelError.deviceUnavailable
    }

    func cancelAndUnload() async {}
}
