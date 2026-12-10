import FirebaseFirestore
import SwiftUI
import UIKit

@MainActor
protocol GraphReviewListingAccess: AnyObject {
    func start(onInvalidated: @escaping @MainActor () -> Void) throws
    func capture() async throws -> GraphCandidateListing
    func publish(_ listing: GraphCandidateListing, apply: (GraphCandidateListing) throws -> Void) throws
    func stop()
}

@MainActor
private final class LiveGraphReviewListing: GraphReviewListingAccess {
    private let repository: GraphCandidateRepository
    private var observation: GraphCandidateObservation?
    init(auth: AuthService, keys: UserKeyStore) { repository = GraphCandidateRepository(auth: auth, keys: keys) }
    func start(onInvalidated: @escaping @MainActor () -> Void) throws {
        if observation == nil { observation = try repository.observe { MainActor.assumeIsolated { onInvalidated() } } }
    }
    func capture() async throws -> GraphCandidateListing {
        guard let observation else { throw GraphCandidateError.unavailable }
        return try await repository.confirmedListing(observation: observation)
    }
    func publish(_ listing: GraphCandidateListing, apply: (GraphCandidateListing) throws -> Void) throws {
        guard let observation else { throw GraphCandidateError.unavailable }
        try repository.publish(listing, observation: observation, apply: apply)
    }
    func stop() { observation?.close(); observation = nil }
}

@MainActor
final class GraphReviewListModel: ObservableObject {
    @Published private(set) var locators: [GraphCandidateLocator] = []
    @Published private(set) var available = false
    private let repository: any GraphReviewListingAccess
    private let currentScope: @MainActor () -> KnowledgeGraphScope?
    private let scope: KnowledgeGraphScope
    private var generation = UUID()
    private var active = false
    private var reloadTask: Task<Void, Never>?
    private var manualTask: Task<Void, Never>?
    private(set) var sessionToken = UUID()
    private let retryDelay: UInt64

    init(scope: KnowledgeGraphScope, repository: any GraphReviewListingAccess,
         currentScope: @escaping @MainActor () -> KnowledgeGraphScope?, retryDelay: UInt64 = 150_000_000) {
        self.scope = scope; self.repository = repository; self.currentScope = currentScope; self.retryDelay = retryDelay
    }

    private var scopeIsCurrent: Bool { currentScope() == scope }

    func checkScope() { if !scopeIsCurrent { stop() } }

    func start() async {
        guard !Task.isCancelled else { return }
        active = true
        sessionToken = UUID()
        await load(session: sessionToken)
    }

    func retry() {
        guard active else { return }
        manualTask?.cancel()
        let session = sessionToken
        manualTask = Task { [weak self] in
            guard let self else { return }
            await self.load(session: session)
        }
    }

    func load(session: UUID) async {
        guard active, session == sessionToken, !Task.isCancelled else { return }
        let request = UUID()
        generation = request
        do {
            guard scopeIsCurrent else { throw GraphCandidateError.staleSession }
            try repository.start { [weak self] in self?.sourceChanged() }
            let listing = try await repository.capture()
            try repository.publish(listing) { result in
                guard !Task.isCancelled, self.active, self.sessionToken == session,
                      self.generation == request, self.scopeIsCurrent,
                      result.accountID == self.scope.accountID, result.keyGeneration == self.scope.keyGeneration else {
                    throw GraphCandidateError.staleSession
                }
                self.locators = result.locators.filter { (try? GraphEvidenceReference($0.sourceID).kind) == .journal }
                self.available = true
            }
        } catch {
            guard !Task.isCancelled, active, sessionToken == session, generation == request else { return }
            if scopeIsCurrent { invalidate() } else { stop() }
        }
    }

    private func sourceChanged() {
        invalidate()
        reloadTask?.cancel()
        guard active else { return }
        guard scopeIsCurrent else { stop(); return }
        let delay = retryDelay
        let session = sessionToken
        reloadTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, self.active, self.sessionToken == session, !Task.isCancelled else { return }
            await self.load(session: session)
        }
    }

    func invalidate() { generation = UUID(); locators = []; available = false }
    func stop() {
        active = false; sessionToken = UUID()
        reloadTask?.cancel(); reloadTask = nil; manualTask?.cancel(); manualTask = nil
        repository.stop(); invalidate()
    }
}

/// Candidate metadata is a locator only. Each destination independently
/// verifies and observes the actual journal before exposing its suggestions.
struct GraphReviewListView: View {
    @StateObject private var model: GraphReviewListModel
    private let auth: AuthService
    private let keys: UserKeyStore
    private let accountID: String
    @State private var selected: GraphCandidateLocator?
    @State private var showReview = false
    @State private var keyObservation: UUID?

    init(auth: AuthService, keys: UserKeyStore, accountID: String) {
        self.auth = auth; self.keys = keys; self.accountID = accountID
        let scope = KnowledgeGraphScope(accountID: accountID, keyGeneration: keys.generation)
        _model = StateObject(wrappedValue: GraphReviewListModel(scope: scope,
            repository: LiveGraphReviewListing(auth: auth, keys: keys), currentScope: {
                guard UIApplication.shared.isProtectedDataAvailable, auth.currentUserId == accountID,
                      keys.ownerID == accountID, keys.currentCipher != nil else { return nil }
                return .init(accountID: accountID, keyGeneration: keys.generation)
            }))
    }

    var body: some View {
        ThemedScroll {
            VStack(alignment: .leading, spacing: Spacing.m) {
                if !model.available {
                    Text("Suggestions are unavailable. Try again when your journal is unlocked.")
                    Button("Retry") { model.retry() }
                } else if model.locators.isEmpty {
                    Text("No journal suggestions to review.")
                } else {
                    ForEach(Array(model.locators.enumerated()), id: \.offset) { index, locator in
                        Button("Journal suggestion \(index + 1)") {
                            model.checkScope()
                            guard model.available, model.locators.contains(locator) else { return }
                            selected = locator; showReview = true
                        }.frame(minHeight: 44)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("Review suggestions")
        .task {
            guard !Task.isCancelled else { return }
            let token = keys.observeGeneration { model.stop() }
            keyObservation = token
            defer {
                keys.removeGenerationObserver(token)
                if keyObservation == token { keyObservation = nil; model.stop() }
            }
            guard !Task.isCancelled else { return }
            let changes = auth.authStateStream()
            let authTask = Task { @MainActor in
                defer { if keyObservation == token { model.stop() } }
                for await _ in changes {
                    guard !Task.isCancelled, keyObservation == token else { return }
                    model.checkScope()
                }
            }
            await withTaskCancellationHandler {
                await model.start()
                await authTask.value
            } onCancel: {
                authTask.cancel()
            }
        }
        .onDisappear {
            model.stop()
            if let keyObservation { keys.removeGenerationObserver(keyObservation); self.keyObservation = nil }
        }
        .navigationDestination(isPresented: $showReview) {
            if let selected { JournalGraphReviewDestination(locator: selected, auth: auth, keys: keys, accountID: accountID) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            model.stop()
        }
    }
}

private struct JournalGraphReviewDestination: View {
    private let provider: JournalGraphReviewProvider?
    init(locator: GraphCandidateLocator, auth: AuthService, keys: UserKeyStore, accountID: String) {
        provider = try? JournalGraphReviewProvider(locator: locator, auth: auth, keys: keys, accountID: accountID)
    }
    var body: some View {
        if let provider { GraphSuggestionReviewView(provider: provider) }
        else { Text("This suggestion is unavailable.") }
    }
}
