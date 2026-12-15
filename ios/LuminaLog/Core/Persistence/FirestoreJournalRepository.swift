import Foundation
import OSLog
import FirebaseFirestore

/// Thrown when an encrypted write is attempted before the user's key is loaded.
enum CryptoUnavailableError: LocalizedError {
    case keyNotLoaded
    var errorDescription: String? {
        switch self {
        case .keyNotLoaded: return "Your secure key is not ready yet. Try again in a moment."
        }
    }
}

/// `JournalRepository` backed by the top-level `journals` collection,
/// always filtered by the signed-in user's id (spec §3).
///
/// Note: the recent-entries query (`userId ==` + `order by createdAt desc`)
/// requires a Firestore composite index (see README).
@MainActor
final class FirestoreJournalRepository: JournalRepository {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "firestore")

    private let db: Firestore
    private let auth: AuthService
    private let keys: UserKeyStore

    init(auth: AuthService, keys: UserKeyStore, db: Firestore = .firestore()) {
        self.auth = auth
        self.keys = keys
        self.db = db
    }

    private var journals: CollectionReference {
        db.collection("journals")
    }

    // MARK: - JournalRepository

    func recentEntries(limit: Int) -> AsyncStream<[JournalEntry]> {
        AsyncStream { continuation in
            guard let uid = self.auth.currentUserId else {
                continuation.yield([])
                continuation.finish()
                return
            }
            let listener = self.journals
                .whereField("userId", isEqualTo: uid)
                .order(by: "createdAt", descending: true)
                .limit(to: limit)
                .addSnapshotListener { snapshot, error in
                    guard let snapshot else {
                        // Keep the stream alive; the listener recovers on the
                        // next good snapshot (see protocol stream convention).
                        Self.logger.error("""
                        recentEntries listener error (journals where userId == \(uid, privacy: .private) \
                        order by createdAt desc limit \(limit)): \
                        \(error?.localizedDescription ?? "unknown", privacy: .public)
                        """)
                        return
                    }
                    guard let cipher = self.keys.currentCipher else {
                        continuation.yield([]); return
                    }
                    let entries = snapshot.documents.compactMap {
                        JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
                    }
                    continuation.yield(entries)
                }
            continuation.onTermination = { _ in listener.remove() }
        }
    }

    func entriesToday(timezone: TimeZone) -> AsyncStream<[JournalEntry]> {
        AsyncStream { continuation in
            guard let uid = self.auth.currentUserId else {
                continuation.yield([])
                continuation.finish()
                return
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timezone
            let startOfDay = calendar.startOfDay(for: Date())
            let listener = self.journals
                .whereField("userId", isEqualTo: uid)
                .whereField("createdAt", isGreaterThanOrEqualTo: Timestamp(date: startOfDay))
                .order(by: "createdAt", descending: true)
                .addSnapshotListener { snapshot, error in
                    guard let snapshot else {
                        // Keep the stream alive; the listener recovers on the
                        // next good snapshot (see protocol stream convention).
                        Self.logger.error("""
                        entriesToday listener error (journals where userId == \(uid, privacy: .private) \
                        createdAt >= startOfDay order by createdAt desc): \
                        \(error?.localizedDescription ?? "unknown", privacy: .public)
                        """)
                        return
                    }
                    guard let cipher = self.keys.currentCipher else {
                        continuation.yield([]); return
                    }
                    let entries = snapshot.documents.compactMap {
                        JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
                    }
                    continuation.yield(entries)
                }
            continuation.onTermination = { _ in listener.remove() }
        }
    }

    func entries(after: Date?, limit: Int) async throws -> [JournalEntry] {
        guard let uid = auth.currentUserId else { return [] }
        var query: Query = journals
            .whereField("userId", isEqualTo: uid)
            .order(by: "createdAt", descending: true)
        if let after {
            query = query.whereField("createdAt", isLessThan: Timestamp(date: after))
        }
        guard let cipher = keys.currentCipher else { return [] }
        let snapshot = try await query.limit(to: limit).getDocuments()
        return snapshot.documents.compactMap {
            JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
        }
    }

    /// Batch size for a document-id `in` query.
    private static let idBatchSize = 10

    func fetchEntries(ids: [String]) async throws -> [JournalEntry] {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { return [] }
        var seen = Set<String>()
        let unique = ids.filter { !$0.isEmpty && !$0.contains("/") && seen.insert($0).inserted }
        guard !unique.isEmpty else { return [] }
        let batches = stride(from: 0, to: unique.count, by: Self.idBatchSize).map {
            Array(unique[$0..<min($0 + Self.idBatchSize, unique.count)])
        }
        let journals = self.journals
        let found = try await withThrowingTaskGroup(of: [JournalEntry].self) { group in
            for batch in batches {
                group.addTask { @MainActor in
                    let snapshot = try await journals
                        .whereField("userId", isEqualTo: uid)
                        .whereField(FieldPath.documentID(), in: batch)
                        .getDocuments()
                    return snapshot.documents.compactMap {
                        JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
                    }
                }
            }
            var all: [JournalEntry] = []
            for try await entries in group { all += entries }
            return all
        }
        // The account may have changed while the reads were in flight.
        guard auth.currentUserId == uid else { return [] }
        return found.filter { $0.userId == uid }
    }

    func fetchAllEntries() async throws -> [JournalEntry] {
        guard let uid = auth.currentUserId else { return [] }
        guard let cipher = keys.currentCipher else { return [] }
        return try await allEntries(uid: uid, cipher: cipher).entries
    }

    /// Every entry for `uid`. The server is asked at most once per gate window;
    /// in between, the local cache answers (see `ServerReadGate`).
    private func allEntries(uid: String, cipher: FieldCipher) async throws -> (entries: [JournalEntry], confirmed: Bool) {
        let key = "journals:" + uid
        let gate = ServerReadGate.shared
        let wasFresh = gate.isFresh(key)
        let snapshot = try await journals
            .whereField("userId", isEqualTo: uid)
            .order(by: "createdAt", descending: true)
            .getDocuments(source: wasFresh ? .cache : .default)
        if !snapshot.metadata.isFromCache { gate.confirm(key) }
        let entries = snapshot.documents.compactMap {
            JournalEntry(documentId: $0.documentID, data: $0.data(), cipher: cipher)
        }
        // Confirmed only when the server answered (now, or within the window) and
        // every doc decoded: a dropped doc would otherwise look missing to sweeps.
        let complete = (wasFresh || !snapshot.metadata.isFromCache) && entries.count == snapshot.documents.count
        return (entries, complete)
    }

    func fetchAllEntriesWithSource() async throws -> (entries: [JournalEntry], isFromServer: Bool) {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { return ([], false) }
        let result = try await allEntries(uid: uid, cipher: cipher)
        return (result.entries, result.confirmed)
    }

    func entry(id: String) -> AsyncStream<JournalEntry?> {
        AsyncStream { continuation in
            let listener = self.journals.document(id)
                .addSnapshotListener { snapshot, error in
                    guard let snapshot else {
                        // Keep the stream alive; the listener recovers on the
                        // next good snapshot (see protocol stream convention).
                        Self.logger.error("""
                        entry listener error (journals/\(id, privacy: .private)): \
                        \(error?.localizedDescription ?? "unknown", privacy: .public)
                        """)
                        return
                    }
                    guard let cipher = self.keys.currentCipher else {
                        continuation.yield(nil); return
                    }
                    if let data = snapshot.data() {
                        continuation.yield(JournalEntry(documentId: snapshot.documentID, data: data, cipher: cipher))
                    } else {
                        continuation.yield(nil)
                    }
                }
            continuation.onTermination = { _ in listener.remove() }
        }
    }

    func save(_ entry: JournalEntry) async throws {
        guard let userId = auth.currentUserId, userId == entry.userId,
              keys.ownerID == userId, let cipher = keys.currentCipher else {
            throw CryptoUnavailableError.keyNotLoaded
        }
        // `merge: true` on updates (not a full replace): the background pipeline
        // re-saves an entry on every status transition with a fresh `JournalEntry`
        // whose AI fields are nil, and `firestoreData` omits `summary`/`insights`/
        // `prompts` when nil.
        var data = try entry.firestoreData(cipher: cipher)
        if entry.processingError == nil { data["processingError"] = FieldValue.delete() }
        try await journals.document(entry.id).setData(data, merge: true)
    }

    func updateAIFields(
        id: String,
        title: String?,
        summary: AIGeneration?,
        insights: AIGeneration?,
        prompts: AIPrompts?
    ) async throws {
        guard let cipher = keys.currentCipher else { throw CryptoUnavailableError.keyNotLoaded }
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        var payload: [String: Any] = [:]
        if let title, !title.isEmpty { payload["title"] = try cipher.sealed(title, "journals.title") }
        if let summary { payload["summary"] = try summary.firestoreData(cipher: cipher, context: "journals.summary") }
        if let insights { payload["insights"] = try insights.firestoreData(cipher: cipher, context: "journals.insights") }
        if let prompts { payload["prompts"] = try prompts.firestoreData(cipher: cipher) }
        guard !payload.isEmpty else { return }
        // Apply the write locally and return WITHOUT awaiting the backend ack.
        // Firestore applies the mutation to the local cache synchronously and fires
        // local snapshot listeners immediately; only durability is asynchronous.
        // Awaiting the ack here (the async `updateData`) hangs the caller — and the
        // summary/insights/prompts spinner, which gates on this write completing —
        // whenever `firestore.googleapis.com` is unreachable while our own API is
        // reachable, even though the local write already succeeded. Durability
        // flushes in the background; a genuine failure (including `notFound` if the
        // entry was deleted mid-generation — benign, the live stream nulls it out)
        // is logged, not surfaced. `updateData` (unlike `setData`) never resurrects
        // a deleted document. This scoping is deliberate: AI fields are the only
        // write whose UI gates on the ack.
        let batch = db.batch()
        batch.updateData(payload, forDocument: journals.document(id))
        batch.commit { error in
            if let error {
                Self.logger.error("""
                updateAIFields background flush failed (journals/\(id, privacy: .private)): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

    func updateCognitiveMap(id: String, map: CognitiveMapGeneration) async throws {
        guard let cipher = keys.currentCipher else { throw CryptoUnavailableError.keyNotLoaded }
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        let payload: [String: Any] = [
            "cognitiveMap": try map.firestoreData(cipher: cipher),
        ]
        // Same fire-and-forget shape as updateAIFields: Firestore applies the mutation
        // to the local cache synchronously and fires local listeners immediately, so
        // the Map tab lights up without waiting on durability. `updateData` (unlike
        // `setData`) never resurrects a deleted document, which matters because
        // generation is async and the entry can be deleted while a map is in flight.
        let batch = db.batch()
        batch.updateData(payload, forDocument: journals.document(id))
        batch.commit { error in
            if let error {
                Self.logger.error("""
                updateCognitiveMap background flush failed (journals/\(id, privacy: .private)): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

    func updateContent(
        id: String,
        content: String,
        wordCount: Int,
        contentEditedAt: Date,
        appendedMedia: [MediaItem]
    ) async throws {
        guard let cipher = keys.currentCipher else { throw CryptoUnavailableError.keyNotLoaded }
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        var payload: [String: Any] = [
            "content": try cipher.sealed(content, "journals.content"),
            "wordCount": wordCount,
            "contentEditedAt": Timestamp(date: contentEditedAt),
            "updatedAt": FieldValue.serverTimestamp(),
        ]
        if !appendedMedia.isEmpty {
            // Media metadata (s3Key/kind/duration) is not field-encrypted; only
            // the S3 bytes are. arrayUnion appends without clobbering existing media.
            payload["media"] = FieldValue.arrayUnion(appendedMedia.map(\.firestoreData))
        }
        let batch = db.batch()
        batch.updateData(payload, forDocument: journals.document(id))
        do {
            try await batch.commit()
        } catch let error as NSError
            where error.domain == FirestoreErrorDomain
                && error.code == FirestoreErrorCode.notFound.rawValue {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
    }

    func applyEntryEdit(
        id: String,
        title: String,
        content: String,
        wordCount: Int,
        contentEditedAt: Date?,
        edit: EditRecord
    ) async throws {
        guard let cipher = keys.currentCipher else { throw CryptoUnavailableError.keyNotLoaded }
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        var payload: [String: Any] = [
            "title": try cipher.sealed(title, "journals.title"),
            "content": try cipher.sealed(content, "journals.content"),
            "wordCount": wordCount,
            "updatedAt": FieldValue.serverTimestamp(),
            "editHistory": FieldValue.arrayUnion([edit.firestoreData]),
        ]
        if let contentEditedAt {
            payload["contentEditedAt"] = Timestamp(date: contentEditedAt)
        }
        let batch = db.batch()
        batch.updateData(payload, forDocument: journals.document(id))
        do {
            try await batch.commit()
        } catch let error as NSError
            where error.domain == FirestoreErrorDomain
                && error.code == FirestoreErrorCode.notFound.rawValue {
            throw JournalRepositoryError.entryNotFound(id: id)
        }
    }

    func delete(id: String) async throws {
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        let batch = db.batch()
        batch.deleteDocument(journals.document(id))
        try await batch.commit()
    }

    func setExcludeFromShare(entryId: String, value: Bool) async throws {
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        let batch = db.batch()
        batch.updateData([
            "excludeFromShare": value,
        ], forDocument: journals.document(entryId))
        try await batch.commit()
    }

    func countEntries(on date: Date, excluding draftId: String) async throws -> Int {
        guard let uid = auth.currentUserId else { return 0 }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: date)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return 0 }
        let snapshot = try await journals
            .whereField("userId", isEqualTo: uid)
            .whereField("createdAt", isGreaterThanOrEqualTo: Timestamp(date: start))
            .whereField("createdAt", isLessThan: Timestamp(date: end))
            .getDocuments()
        return snapshot.documents.filter { $0.documentID != draftId }.count
    }
}
