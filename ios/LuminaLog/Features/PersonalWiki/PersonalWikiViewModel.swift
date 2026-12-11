import Foundation
import UIKit

/// The provider must synchronously invalidate observers when an observed
/// account, key, source or permission change makes a snapshot unsafe. It must
/// validate both the snapshot revision and all current source permissions.
@MainActor
protocol PersonalWikiSnapshotProvider: AnyObject {
    var supportsFullSources: Bool { get }
    func publishSnapshot(includeFullSources: Bool, apply: @MainActor (PersonalWikiSnapshot) throws -> Void) async throws
    func withCurrent(_ identity: PersonalWikiSnapshot.Identity, apply: () throws -> Void) throws
    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any PersonalWikiObservation
}

@MainActor
protocol PersonalWikiObservation: AnyObject {
    func cancel()
}

enum PersonalWikiExportChoice {
    case excerpts
    case fullSources

    var sourceScope: PersonalWikiCompiler.SourceScope {
        switch self {
        case .excerpts: return .excerpts
        case .fullSources: return .fullSources
        }
    }
}

@MainActor
final class PersonalWikiViewModel: ObservableObject {
    enum State: Equatable { case loading, ready, unavailable, locked }
    enum ExportResult: Equatable { case none, completed, unsupportedDestination, failed }

    @Published private(set) var state: State = .loading
    @Published private(set) var snapshot: PersonalWikiSnapshot?
    @Published private(set) var isExporting = false
    @Published private(set) var exportResult: ExportResult = .none
    private let provider: any PersonalWikiSnapshotProvider
    private var observation: (any PersonalWikiObservation)?
    private var lockObserver: NSObjectProtocol?
    private var generation = UUID()
    private var exportTask: Task<Void, Never>?

    var supportsFullSources: Bool { provider.supportsFullSources }

    init(provider: any PersonalWikiSnapshotProvider) {
        self.provider = provider
        observation = provider.observeInvalidation { [weak self] in self?.invalidate() }
        lockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.invalidate() }
        }
    }

    deinit {
        exportTask?.cancel()
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
    }

    func reload() async {
        if observation == nil {
            observation = provider.observeInvalidation { [weak self] in self?.invalidate() }
        }
        let request = UUID(); generation = request
        snapshot = nil; state = .loading; exportResult = .none
        do {
            try await provider.publishSnapshot(includeFullSources: false) { captured in
                guard !Task.isCancelled, generation == request else { throw CancellationError() }
                guard captured.sources.allSatisfy({ $0.fullText == nil }) else {
                    throw PersonalWikiError.invalidIdentity
                }
                _ = try PersonalWikiCompiler().compile(captured)
                guard generation == request else { throw CancellationError() }
                snapshot = captured
                state = .ready
            }
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            snapshot = nil; state = .unavailable
        }
    }

    func invalidate() {
        generation = UUID()
        exportTask?.cancel()
        exportTask = nil
        snapshot = nil
        isExporting = false
        exportResult = .none
        state = .locked
    }

    func stop() {
        observation?.cancel()
        observation = nil
        invalidate()
    }

    /// Call at every action boundary. A provider may become stale between
    /// callbacks, so an old in-memory snapshot is never sufficient authority.
    func validSnapshot() -> PersonalWikiSnapshot? {
        guard let snapshot, state == .ready else { return nil }
        do { try provider.withCurrent(snapshot.identity) {}; return snapshot }
        catch { invalidate(); return nil }
    }

    /// Re-resolve view actions against the same currently authorized snapshot.
    /// A SwiftUI event may arrive from a view rendered before a refresh.
    func validatedPage(id: String, identity: PersonalWikiSnapshot.Identity) -> PersonalWikiSnapshot.Page? {
        guard let snapshot = validSnapshot(), snapshot.identity == identity else { return nil }
        return snapshot.pages.first { $0.entityID == id }
    }

    func validatedSource(id: String, revision: String,
                         identity: PersonalWikiSnapshot.Identity) -> PersonalWikiSnapshot.Source? {
        guard let snapshot = validSnapshot(), snapshot.identity == identity else { return nil }
        return snapshot.sources.first { $0.id == id && $0.revision == revision }
    }

    /// Apply the share payload while both observed owner and source epochs
    /// remain current. The caller must clear the sheet on invalidation.
    func publishStandaloneMarkdown(pageID: String, identity: PersonalWikiSnapshot.Identity,
                                   apply: (String) throws -> Void) throws {
        guard let snapshot, state == .ready, snapshot.identity == identity,
              snapshot.pages.contains(where: { $0.entityID == pageID }) else {
            throw PersonalWikiError.invalidIdentity
        }
        try provider.withCurrent(identity) {
            let markdown = try PersonalWikiCompiler().compileSinglePage(snapshot, entityID: pageID)
            try apply(markdown)
        }
    }

    func export(to parent: URL, choice: PersonalWikiExportChoice,
                expectedIdentity: PersonalWikiSnapshot.Identity) {
        guard !isExporting, let current = validSnapshot(), current.identity == expectedIdentity else { return }
        let request = generation
        isExporting = true
        exportResult = .none
        exportTask = Task { [weak self] in
            guard let self else { return }
            let scoped = parent.startAccessingSecurityScopedResource()
            defer { if scoped { parent.stopAccessingSecurityScopedResource() } }
            do {
                let captured: PersonalWikiSnapshot
                switch choice {
                case .excerpts: captured = current
                case .fullSources:
                    guard provider.supportsFullSources else { throw PersonalWikiError.missingFullSource }
                    var full: PersonalWikiSnapshot?
                    try await provider.publishSnapshot(includeFullSources: true) { value in
                        guard value.identity == current.identity else { throw PersonalWikiError.invalidIdentity }
                        full = value
                    }
                    guard let full else { throw PersonalWikiError.invalidIdentity }
                    captured = full
                }
                try Task.checkCancellation()
                guard generation == request else { throw CancellationError() }
                let destination = parent.appendingPathComponent("Argo-Wiki-\(UUID().uuidString)", isDirectory: true)
                _ = try await PersonalWikiExporter().export(captured, to: destination, sourceScope: choice.sourceScope,
                    withCurrent: { identity, apply in
                        guard self.generation == request else { throw CancellationError() }
                        try self.provider.withCurrent(identity, apply: apply)
                    }) { identity in
                        guard self.generation == request else { throw CancellationError() }
                        try self.provider.withCurrent(identity) {}
                    }
                guard generation == request else { return }
                isExporting = false; exportResult = .completed; exportTask = nil
            } catch is CancellationError {
                if generation == request { isExporting = false; exportTask = nil }
            } catch PersonalWikiError.unsupportedDestination {
                if generation == request { isExporting = false; exportResult = .unsupportedDestination; exportTask = nil }
            } catch {
                if generation == request { isExporting = false; exportResult = .failed; exportTask = nil }
            }
        }
    }
}
