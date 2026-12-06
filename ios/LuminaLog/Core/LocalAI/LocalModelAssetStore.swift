import CryptoKit
import Foundation

protocol LocalModelAssetProviding: Sendable {
    func installedDirectory(modelID: String) async throws -> URL?
}

protocol LocalModelAssetDownloading: Sendable {
    func download(
        from url: URL, to file: URL, progress: @escaping @Sendable (Int64) -> Void
    ) async throws
}

actor LocalModelAssetStore: LocalModelAssetProviding {
    private let root: URL
    private let catalog: LocalModelCatalog
    private let downloader: any LocalModelAssetDownloading
    private let freeBytes: @Sendable () -> Int64?
    private var installing = false

    init(
        root: URL,
        catalog: LocalModelCatalog = .curated,
        downloader: any LocalModelAssetDownloading = PublicModelAssetDownloader(),
        freeBytes: @escaping @Sendable () -> Int64?
    ) {
        self.root = root
        self.catalog = catalog
        self.downloader = downloader
        self.freeBytes = freeBytes
    }

    static func live() -> LocalModelAssetStore {
        let support = URL.applicationSupportDirectory
        return LocalModelAssetStore(root: support.appending(path: "LocalModels", directoryHint: .isDirectory)) {
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            return try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
        }
    }

    nonisolated func downloadIssue(for model: LocalModelDescriptor) -> LocalModelError? {
        // If the capacity estimate is unavailable, let the filesystem decide.
        guard let available = freeBytes(), available < model.requiredFreeBytes else { return nil }
        return .insufficientStorage
    }

    func installedDirectory(modelID: String) throws -> URL? {
        let model = try catalog.model(id: modelID)
        let directory = revisionDirectory(for: model)
        guard verifiedRevision(in: directory) == model.revision else { return nil }

        // Verify the published installation still has every file. The marker is
        // written only after streaming SHA-256 verification in the staging folder.
        for asset in model.artifacts {
            let file = directory.appending(path: asset.filename)
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize,
                  Int64(size) == asset.byteCount else { return nil }
        }
        return directory
    }

    func install(
        modelID: String, progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> URL {
        let model = try catalog.model(id: modelID)
        guard !installing else { throw LocalModelError.downloadInProgress }
        try Task.checkCancellation()
        if let installed = try installedDirectory(modelID: modelID) {
            try? removeRevisions(of: model, keeping: installed)
            return installed
        }
        let files = FileManager.default
        let staging = root.appending(path: ".staging-" + UUID().uuidString, directoryHint: .isDirectory)
        defer {
            try? files.removeItem(at: staging)
            installing = false
        }

        do {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            var modelRoot = root
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try modelRoot.setResourceValues(resourceValues)
            try reclaimAbandonedStaging()
            installing = true
            if let issue = downloadIssue(for: model) { throw issue }
            try files.createDirectory(at: staging, withIntermediateDirectories: false)

            var verifiedBytes: Int64 = 0
            for artifact in model.artifacts {
                try Task.checkCancellation()
                let stagedFile = staging.appending(path: artifact.filename)
                let previousBytes = verifiedBytes
                do {
                    try await downloader.download(from: model.assetURL(for: artifact), to: stagedFile) { received in
                        progress(previousBytes + min(max(0, received), artifact.byteCount))
                    }
                } catch {
                    try Task.checkCancellation()
                    if let failure = error as? LocalModelError { throw failure }
                    throw LocalModelError.downloadFailed
                }
                try Self.verify(stagedFile, artifact: artifact)
                verifiedBytes += artifact.byteCount
                progress(verifiedBytes)
            }

            try Task.checkCancellation()
            let destination = revisionDirectory(for: model)
            try Data(model.revision.utf8).write(to: staging.appending(path: ".verified"), options: .atomic)
            // Staging and destination are siblings on the same volume. Never
            // replace an existing revision until every new artifact is verified.
            try Task.checkCancellation()
            if files.fileExists(atPath: destination.path) {
                _ = try files.replaceItemAt(destination, withItemAt: staging)
            } else {
                try files.moveItem(at: staging, to: destination)
            }
            // Publishing has succeeded. An old directory that cannot be
            // deleted can still be reclaimed on a later explicit Remove.
            try? removeRevisions(of: model, keeping: destination)
            return destination
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LocalModelError {
            throw error
        } catch {
            throw LocalModelError.fileOperationFailed
        }
    }

    // Refresh can enter this actor while the downloader is suspended.
    func reclaimAbandonedStaging() throws {
        let files = FileManager.default
        guard !installing, files.fileExists(atPath: root.path) else { return }
        for entry in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = entry.lastPathComponent
            if name.hasPrefix(".staging-"), UUID(uuidString: String(name.dropFirst(".staging-".count))) != nil {
                try files.removeItem(at: entry)
            }
        }
    }

    func remove(modelID: String) throws {
        let model = try catalog.model(id: modelID)
        guard !installing else { throw LocalModelError.downloadInProgress }
        do {
            try removeRevisions(of: model, keeping: nil)
        } catch {
            throw LocalModelError.fileOperationFailed
        }
    }

    private func removeRevisions(of model: LocalModelDescriptor, keeping destination: URL?) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: root.path) else { return }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let prefix = model.id + "-"
        let current = revisionDirectory(for: model).lastPathComponent
        for directory in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) {
            let name = directory.lastPathComponent
            guard name.hasPrefix(prefix), name != destination?.lastPathComponent else { continue }
            let properties = try directory.resourceValues(forKeys: keys)
            guard properties.isDirectory == true, properties.isSymbolicLink == false else { continue }
            let revision = String(name.dropFirst(prefix.count))
            // The persisted marker disambiguates old revisions from any
            // other model whose ID happens to begin with the same prefix.
            guard name == current || verifiedRevision(in: directory) == revision else { continue }
            try files.removeItem(at: directory)
        }
    }

    private func revisionDirectory(for model: LocalModelDescriptor) -> URL {
        root.appending(path: "\(model.id)-\(model.revision)", directoryHint: .isDirectory)
    }

    private func verifiedRevision(in directory: URL) -> String? {
        try? String(contentsOf: directory.appending(path: ".verified"), encoding: .utf8)
    }

    private static func verify(_ file: URL, artifact: LocalModelArtifact) throws {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize,
              Int64(size) == artifact.byteCount else { throw LocalModelError.integrityCheckFailed }

        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var hash = SHA256()
        while let bytes = try reader.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == artifact.sha256 else { throw LocalModelError.integrityCheckFailed }
    }
}

final class PublicModelAssetDownloader: NSObject, LocalModelAssetDownloading, @unchecked Sendable {
    func download(
        from url: URL, to file: URL, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        // Invalidation is asynchronous. A subsequent artifact must not open
        // another session with the identifier of a session still closing.
        let identifier = "com.konradgnat.luminalog.model-download." + UUID().uuidString
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil

        let delegate = PublicAssetDownloadDelegate(progress: progress)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let cancellation = DownloadCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: URLRequest(url: url))
                let active = ActiveDownload(session: session, task: task, file: file, continuation: continuation)
                delegate.active = active
                if cancellation.register(active) { task.resume() }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private final class DownloadCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var active: ActiveDownload?
        private var cancelled = false

        func register(_ active: ActiveDownload) -> Bool {
            lock.lock()
            if cancelled {
                lock.unlock()
                active.cancel()
                return false
            }
            self.active = active
            lock.unlock()
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let active = self.active
            lock.unlock()
            active?.cancel()
        }
    }

    fileprivate final class ActiveDownload: @unchecked Sendable {
        let session: URLSession
        let task: URLSessionDownloadTask
        let file: URL
        let continuation: CheckedContinuation<Void, Error>
        private let lock = NSLock()
        private var didComplete = false

        init(session: URLSession, task: URLSessionDownloadTask, file: URL,
             continuation: CheckedContinuation<Void, Error>) {
            self.session = session
            self.task = task
            self.file = file
            self.continuation = continuation
        }

        func complete(_ result: Result<Void, Error>) -> Bool {
            lock.lock()
            guard !didComplete else {
                lock.unlock()
                return false
            }
            didComplete = true
            lock.unlock()
            switch result {
            case .success: continuation.resume()
            case .failure(let error): continuation.resume(throwing: error)
            }
            return true
        }

        func cancel() {
            task.cancel()
            if complete(.failure(CancellationError())) { session.invalidateAndCancel() }
        }
    }
}

private final class PublicAssetDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Int64) -> Void
    var active: PublicModelAssetDownloader.ActiveDownload?

    init(progress: @escaping @Sendable (Int64) -> Void) {
        self.progress = progress
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(),
              host == "huggingface.co" || host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co")
        else {
            completionHandler(nil)
            return
        }
        // Rebuild the request so cookies, credentials and app headers cannot follow redirects.
        completionHandler(URLRequest(url: url))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let disposition: URLSession.AuthChallengeDisposition =
            challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? .performDefaultHandling : .cancelAuthenticationChallenge
        completionHandler(disposition, nil)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let active else { return }
        do {
            guard let response = downloadTask.response as? HTTPURLResponse,
                  response.statusCode == 200 else {
                throw LocalModelError.downloadFailed
            }
            try FileManager.default.removeItemIfPresent(at: active.file)
            try FileManager.default.moveItem(at: location, to: active.file)
            guard active.complete(.success(())) else { return }
        } catch {
            guard active.complete(.failure(error)) else { return }
        }
        active.session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let active, let error else { return }
        let result: Result<Void, Error>
        if (error as NSError).code == NSURLErrorCancelled {
            result = .failure(CancellationError())
        } else {
            result = .failure(error)
        }
        if active.complete(result) { active.session.finishTasksAndInvalidate() }
    }
}

private extension FileManager {
    func removeItemIfPresent(at url: URL) throws {
        if fileExists(atPath: url.path) { try removeItem(at: url) }
    }
}
