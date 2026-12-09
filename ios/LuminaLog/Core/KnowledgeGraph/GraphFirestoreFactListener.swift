import FirebaseFirestore
import Foundation

/// Listens to the signed-in owner's complete facts collection. The listener
/// never creates or changes owner facts and treats unreadable snapshots as an
/// error, rather than interpreting missing data as a deletion.
@MainActor
final class GraphFirestoreFactListener {
    enum ListenerError: Error { case wrongCallbackQueue, accountUnavailable, alreadyStarted }

    private let firestore: Firestore
    private let auth: AuthService
    private let keys: UserKeyStore
    private let accountID: String
    private let keyGeneration: UUID
    private let coordinator: GraphFactSnapshotCoordinator
    private var listener: ListenerRegistration?
    private var authTask: Task<Void, Never>?

    init(firestore: Firestore, auth: AuthService, keys: UserKeyStore, accountID: String,
         coordinator: GraphFactSnapshotCoordinator) {
        self.firestore = firestore
        self.auth = auth
        self.keys = keys
        self.accountID = accountID
        self.keyGeneration = keys.generation
        self.coordinator = coordinator
    }

    func start() throws {
        guard listener == nil else { throw ListenerError.alreadyStarted }
        // Firestore's callback queue can be configured globally. Requiring the
        // main queue makes synchronous invalidation and callback ordering an
        // enforced precondition, not an assumption about a Task hop.
        guard firestore.settings.dispatchQueue === DispatchQueue.main else { throw ListenerError.wrongCallbackQueue }
        guard isCurrentAccount else { throw ListenerError.accountUnavailable }
        let changes = auth.authStateStream()
        authTask = Task { [weak self] in
            for await uid in changes {
                guard let self, !Task.isCancelled else { return }
                if uid != accountID || !isCurrentAccount { stop(); return }
            }
        }
        listener = firestore.collection("userFacts").document(accountID).collection("facts")
            .addSnapshotListener(includeMetadataChanges: true) { [weak self] snapshot, error in
                dispatchPrecondition(condition: .onQueue(.main))
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard error == nil, let snapshot, self.isCurrentAccount, let cipher = self.keys.currentCipher else {
                        self.stop()
                        return
                    }
                    // receive() invalidates the root synchronously before it
                    // invokes this decoder or schedules any database work.
                    self.coordinator.receive(isFromCache: snapshot.metadata.isFromCache,
                                        hasPendingWrites: snapshot.metadata.hasPendingWrites) {
                        let facts = try snapshot.documents.map {
                            try UserFactGraphDecoding.decode($0.data(), id: $0.documentID, cipher: cipher)
                        }
                        guard self.isCurrentAccount else { throw UserFactRepositoryError.accountChanged }
                        return facts
                    }
                }
            }
    }

    private var isCurrentAccount: Bool {
        auth.currentUserId == accountID && keys.ownerID == accountID &&
        keys.generation == keyGeneration && keys.currentCipher != nil
    }

    func stop() {
        listener?.remove()
        listener = nil
        authTask?.cancel()
        authTask = nil
        coordinator.stop()
    }

    deinit {
        listener?.remove()
        authTask?.cancel()
    }
}
