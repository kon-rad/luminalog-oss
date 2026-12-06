import CryptoKit
import Foundation
import Observation

enum LocalModelSelection: Equatable, Sendable {
    case hosted
    case local(modelID: String)
}

enum LocalModelState: Equatable, Sendable {
    case notInstalled
    case downloading(receivedBytes: Int64, totalBytes: Int64)
    case cancelling
    case cancelled
    case installed
    case removing
    case failed(LocalModelError)
}

@MainActor
@Observable
final class LocalModelManager {
    let generator: any LocalTextGenerating
    private let catalog: LocalModelCatalog
    private let assets: LocalModelAssetStore
    private let device: LocalModelDevice
    private let defaults: UserDefaults

    private(set) var accountID: String?
    private(set) var selection: LocalModelSelection = .hosted
    private var states: [String: LocalModelState] = [:]

    @ObservationIgnored private var targetAccountID: String?
    @ObservationIgnored private var accountTransition: Task<Void, Never>?
    @ObservationIgnored private var accountRevision = UUID()
    @ObservationIgnored private var downloadOperation: (modelID: String, id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var removingModelID: String?

    init(
        catalog: LocalModelCatalog = .curated,
        assets: LocalModelAssetStore,
        generator: any LocalTextGenerating,
        device: LocalModelDevice = .current,
        defaults: UserDefaults = .standard
    ) {
        self.catalog = catalog
        self.assets = assets
        self.generator = generator
        self.device = device
        self.defaults = defaults
    }

    var models: [LocalModelDescriptor] { catalog.models }

    var deviceMemoryBytes: UInt64 { device.memoryBytes }

    func setAccount(_ id: String?) async {
        let nextAccount = id.flatMap { $0.isEmpty ? nil : $0 }
        guard nextAccount != targetAccountID else {
            await accountTransition?.value
            return
        }

        targetAccountID = nextAccount
        accountID = nil
        selection = .hosted
        let revision = UUID()
        accountRevision = revision
        let previous = accountTransition
        let transition = Task { [weak self, generator] in
            await previous?.value
            await generator.cancelAndUnload()
            guard let self, accountRevision == revision else { return }
            await refreshInstalled()
            guard accountRevision == revision else { return }
            accountID = nextAccount
            selection = savedSelection(for: nextAccount)
            accountTransition = nil
        }
        accountTransition = transition
        await transition.value
    }

    func select(_ selection: LocalModelSelection) throws {
        guard let accountID else { throw LocalModelError.signedOut }
        let key = preferenceKey(for: accountID)
        switch selection {
        case .hosted:
            defaults.removeObject(forKey: key)
        case .local(let modelID):
            try requirePrepared(modelID: modelID, workload: .text)
            defaults.set(modelID, forKey: key)
        }
        self.selection = selection
    }

    func state(for modelID: String) -> LocalModelState {
        states[modelID] ?? .notInstalled
    }

    func eligibility(for modelID: String, workload: LocalModelWorkload) -> LocalModelEligibility {
        guard let model = try? catalog.model(id: modelID) else {
            return .init(inferenceIssue: .unknownModel, downloadIssue: .unknownModel)
        }
        return .init(
            inferenceIssue: device.inferenceIssue(for: model, workload: workload),
            downloadIssue: state(for: modelID) == .installed ? nil : assets.downloadIssue(for: model)
        )
    }

    func recommendedModel(for workload: LocalModelWorkload) -> LocalModelDescriptor? {
        device.recommendedModel(in: catalog, for: workload)
    }

    /// A conversation can keep using its pinned model after the default changes.
    func requirePrepared(modelID: String, workload: LocalModelWorkload) throws {
        let model = try catalog.model(id: modelID)
        guard accountID != nil else { throw LocalModelError.signedOut }
        if let issue = device.inferenceIssue(for: model, workload: workload) { throw issue }
        guard state(for: modelID) == .installed else { throw LocalModelError.notInstalled }
    }

    func refreshInstalled() async {
        try? await assets.reclaimAbandonedStaging()
        for model in models {
            let original = state(for: model.id)
            switch original {
            case .downloading, .cancelling, .removing:
                continue
            case .notInstalled, .installed, .cancelled, .failed:
                break
            }
            let directory = try? await assets.installedDirectory(modelID: model.id)
            guard state(for: model.id) == original else { continue }
            if directory != nil {
                states[model.id] = .installed
            } else if original == .installed || original == .notInstalled {
                states[model.id] = .notInstalled
            }
        }
    }

    @discardableResult
    func download(modelID: String) -> Task<Void, Never>? {
        guard let model = try? catalog.model(id: modelID),
              state(for: modelID) != .installed,
              downloadOperation == nil, removingModelID == nil else { return nil }

        let id = UUID()
        states[modelID] = .downloading(receivedBytes: 0, totalBytes: model.downloadBytes)
        let progress: @Sendable (Int64) -> Void = { [weak self] received in
            guard let manager = self else { return }
            Task { @MainActor in
                manager.updateProgress(received, modelID: modelID, operationID: id)
            }
        }
        let task = Task { [weak self, assets] in
            let result: LocalModelState
            do {
                _ = try await assets.install(modelID: modelID, progress: progress)
                result = .installed
            } catch is CancellationError {
                result = .cancelled
            } catch {
                result = .failed(error as? LocalModelError ?? .downloadFailed)
            }
            guard let self, downloadOperation?.id == id else { return }
            states[modelID] = result
            downloadOperation = nil
        }
        downloadOperation = (modelID, id, task)
        return task
    }

    func cancelDownload(modelID: String) {
        guard let downloadOperation, downloadOperation.modelID == modelID else { return }
        states[modelID] = .cancelling
        downloadOperation.task.cancel()
    }

    func remove(modelID: String) async throws {
        _ = try catalog.model(id: modelID)
        guard downloadOperation == nil, removingModelID == nil else { throw LocalModelError.downloadInProgress }
        let previous = state(for: modelID)
        states[modelID] = .removing
        removingModelID = modelID
        defer { removingModelID = nil }
        await generator.cancelAndUnload()
        do {
            try await assets.remove(modelID: modelID)
            states[modelID] = .notInstalled
        } catch {
            states[modelID] = previous
            throw error
        }
    }

    private func updateProgress(_ received: Int64, modelID: String, operationID: UUID) {
        guard downloadOperation?.id == operationID,
              case .downloading(let previous, let total) = state(for: modelID),
              received > previous else { return }
        states[modelID] = .downloading(receivedBytes: received, totalBytes: total)
    }

    private func savedSelection(for account: String?) -> LocalModelSelection {
        guard let account, let modelID = defaults.string(forKey: preferenceKey(for: account))
        else { return .hosted }
        // Keep an explicit local choice even if this build lacks its model.
        // Preparation can then report the missing catalog entry.
        return .local(modelID: modelID)
    }

    private func preferenceKey(for account: String) -> String {
        let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return "local-reply-model.\(digest)"
    }
}
