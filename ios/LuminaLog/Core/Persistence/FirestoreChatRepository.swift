import Foundation
import CryptoKit
import OSLog
import FirebaseFirestore

/// `ChatRepository` backed by `chats/{chatId}` and its `messages`
/// subcollection (spec §3).
@MainActor
final class FirestoreChatRepository: ChatRepository {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "firestore")

    private var replayingChats: Set<URL> = []
    private let db: Firestore
    private let auth: AuthService
    private let keys: UserKeyStore
    let syncStatus: LocalChatSyncStatus
    private var authMonitor: Task<Void, Never>?
    private var recovery: Task<Void, Never>?

    private let media: MediaUploader
    /// `chats` for normal conversations; `personaChats${PersonaConfig.collectionSuffix}` for personas.
    let collectionName: String

    static let defaultCollectionName = "chats"
    static var personaCollectionName: String { "personaChats" + PersonaConfig.collectionSuffix }
    private var isPersonaCollection: Bool { collectionName == Self.personaCollectionName }

    init(auth: AuthService, keys: UserKeyStore, media: MediaUploader, db: Firestore = .firestore(),
         syncStatus: LocalChatSyncStatus? = nil, collectionName: String = FirestoreChatRepository.defaultCollectionName) {
        self.collectionName = collectionName
        self.media = media
        self.auth = auth
        self.keys = keys
        self.syncStatus = syncStatus ?? LocalChatSyncStatus()
        self.db = db
        authMonitor = Task { [weak self, auth] in
            for await uid in auth.authStateStream() {
                guard !Task.isCancelled else { break }
                self?.resumeSyncRecovery(for: uid)
            }
        }
    }

    deinit {
        authMonitor?.cancel()
        recovery?.cancel()
    }

    private func resumeSyncRecovery(for uid: String?) {
        recovery?.cancel()
        guard let uid, auth.currentUserId == uid else { return }
        recovery = Task { [auth, db, syncStatus] in
            var delay: UInt64 = 2
            while !Task.isCancelled && auth.currentUserId == uid {
                do {
                    try syncStatus.reload()
                    let pending = syncStatus.pending(for: uid)
                    guard !pending.isEmpty else { return }
                    // Recovered mutations can still be in the SDK's persisted queue.
                    // A missing remote parent is meaningful only after replay settles.
                    try await db.waitForPendingWrites()
                    for receipt in pending {
                        guard !Task.isCancelled, auth.currentUserId == uid else { return }
                        do {
                            let snapshot = try await db.document(receipt.documentPath).getDocument(source: .server)
                            guard !Task.isCancelled, auth.currentUserId == uid else { return }
                            guard !snapshot.metadata.hasPendingWrites, !snapshot.metadata.isFromCache else { continue }
                            let fingerprint = LocalChatWriteReceipt.fingerprint(of: snapshot.data()?[receipt.field])
                            try syncStatus.resolve(receipt, as: fingerprint == receipt.fingerprint ? .confirmed : .unconfirmed)
                        } catch let error as NSError where error.domain == FirestoreErrorDomain
                            && error.code == FirestoreErrorCode.permissionDenied.rawValue {
                            guard !Task.isCancelled, auth.currentUserId == uid else { return }
                            try syncStatus.resolve(receipt, as: .unconfirmed)
                        }
                    }
                    if syncStatus.pending(for: uid).isEmpty { return }
                } catch {
                    // An offline/server/auth transition or protected local storage
                    // leaves the receipt intact until we can verify it for this owner.
                }
                do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) }
                catch { return }
                delay = min(delay * 2, 60)
            }
        }
    }

    private var chatsRef: CollectionReference {
        db.collection(collectionName)
    }

    private func messagesRef(chatId: String) -> CollectionReference {
        chatsRef.document(chatId).collection("messages")
    }

    // MARK: - ChatRepository

    private func cipher(for uid: String) throws -> FieldCipher {
        guard auth.currentUserId == uid, keys.ownerID == uid, let cipher = keys.currentCipher else {
            throw LocalConversationError.unavailable
        }
        return cipher
    }

    func cachedSessionExcerpts(for chat: Chat, matching query: String) async throws -> [String] {
        let uid = chat.userId
        _ = try cipher(for: uid)
        let recent = try await chatsRef.whereField("userId", isEqualTo: uid)
            .order(by: "lastMessageAt", descending: true).limit(to: query.isEmpty ? 8 : 26).getDocuments(source: .cache)
        let key = try cipher(for: uid)
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        let sessions = recent.documents.compactMap { doc -> Chat? in
            guard doc.documentID != chat.id, doc.data()["userId"] as? String == uid,
                  let prior = Chat(documentId: doc.documentID, data: doc.data(), cipher: key),
                  (prior.lastMessageAt >= cutoff || !query.isEmpty) else { return nil }
            return prior
        }
        var candidates: [JournalEntry] = []
        for prior in sessions.prefix(query.isEmpty ? 3 : 25) {
            try Task.checkCancellation()
            let ordered = messagesRef(chatId: prior.id).order(by: "createdAt", descending: true)
            let snapshot = try await (query.isEmpty ? ordered.limit(to: 6) : ordered).getDocuments(source: .cache)
            let currentKey = try cipher(for: uid)
            let messages = snapshot.documents.compactMap { ChatMessage(documentId: $0.documentID, data: $0.data(), cipher: currentKey) }
            let userTurns = messages.filter { $0.role == .user && !$0.text.isEmpty }
            for turn in userTurns.prefix(query.isEmpty ? 1 : userTurns.count) {
                candidates.append(JournalEntry(id: prior.id + "/" + turn.id, userId: uid, type: .text,
                    title: prior.kind == .voice ? "Voice call" : "Text chat", createdAt: turn.createdAt, content: turn.text))
            }
        }
        let selected = EntryRetriever().topK(3, matching: query, in: candidates, now: Date())
        return selected.map { "\($0.title): \(EntryRetriever.excerpt(in: $0.content, matching: query))" }
    }

    func cachedChat(id: String) async throws -> Chat {
        guard !id.isEmpty, !id.contains("/") else { throw LocalConversationError.unavailable }
        guard let uid = auth.currentUserId else { throw LocalModelError.signedOut }
        let snapshot = try await chatsRef.document(id).getDocument(source: .cache)
        let cipher = try cipher(for: uid)
        guard let data = snapshot.data(), data["userId"] as? String == uid,
              let chat = Chat(documentId: id, data: data, cipher: cipher) else {
            throw LocalConversationError.unavailable
        }
        return chat
    }

    func cachedMessages(for chat: Chat) async throws -> [ChatMessage] {
        _ = try await requireLocalChat(chat)
        let snapshot = try await messagesRef(chatId: chat.id)
            .order(by: "createdAt", descending: true).limit(to: 64).getDocuments(source: .cache)
        let cipher = try cipher(for: chat.userId)
        return try snapshot.documents.reversed().map {
            guard let message = ChatMessage(documentId: $0.documentID, data: $0.data(), cipher: cipher) else {
                throw LocalConversationError.unavailable
            }
            return message
        }
    }

    func createLocalChat(_ chat: Chat) async throws {
        guard chat.localModelID != nil, chat.interviewId == nil else { throw LocalConversationError.unavailable }
        var data = try chat.firestoreData(cipher: cipher(for: chat.userId))
        let incarnation = GraphSourceRegistry.newIncarnation()
        data["graphSourceIncarnation"] = incarnation
        data["graphSourceGeneration"] = Int64(1)
        let parent = chatsRef.document(chat.id)
        let registry = GraphSourceRegistry.chatDocument(db: db, uid: chat.userId, chatId: chat.id)
        let batch = db.batch()
        batch.setData(data, forDocument: parent)
        batch.setData(GraphSourceRegistry.createFields(incarnation: incarnation), forDocument: registry)
        try await acceptLocalWrite(for: chat, document: parent, field: "title", payload: data) { completion in
            batch.commit(completion: completion)
        }
    }

    func appendLocalMessage(_ message: ChatMessage, to chat: Chat) async throws {
        let keyGeneration = keys.generation
        _ = try await requireLocalChat(chat)
        guard keys.generation == keyGeneration else { throw CancellationError() }
        let data = try message.firestoreData(cipher: cipher(for: chat.userId))
        let target = messagesRef(chatId: chat.id).document(message.id)
        let batch = db.batch()
        batch.setData(data, forDocument: target)
        batch.updateData(["lastMessageAt": Timestamp(date: message.createdAt),
                          "graphSourceGeneration": FieldValue.increment(Int64(1))], forDocument: chatsRef.document(chat.id))
        batch.updateData(GraphSourceRegistry.updateFields(deleted: false),
                         forDocument: GraphSourceRegistry.chatDocument(db: db, uid: chat.userId, chatId: chat.id))
        try await acceptLocalWrite(for: chat, document: target, field: "text", payload: data) { completion in
            batch.commit(completion: completion)
        }
        if chat.kind == .voice {
            // Firestore now owns a durable encrypted mutation and sync receipt.
            // The staging copy only bridges the gap before local acceptance.
            let file = try pendingFolder(uid: chat.userId, chatId: chat.id).appendingPathComponent(message.id)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }

    func updateLocalTitle(_ title: String, for chat: Chat) async throws {
        let keyGeneration = keys.generation
        _ = try await requireLocalChat(chat)
        guard keys.generation == keyGeneration else { throw CancellationError() }
        let sealed = try cipher(for: chat.userId).encrypt(title, context: "chats.title").firestoreData
        let target = chatsRef.document(chat.id)
        let registry = GraphSourceRegistry.chatDocument(db: db, uid: chat.userId, chatId: chat.id)
        let data: [String: Any] = [
            "title": sealed,
            "graphSourceGeneration": FieldValue.increment(Int64(1)),
        ]
        let batch = db.batch()
        batch.updateData(data, forDocument: target)
        batch.updateData(GraphSourceRegistry.updateFields(deleted: false), forDocument: registry)
        try await acceptLocalWrite(for: chat, document: target, field: "title", payload: data) { completion in
            batch.commit(completion: completion)
        }
    }

    // Enqueue before reading the local cache on the same Firestore client. A fresh
    // ciphertext nonce distinguishes this mutation from an earlier same-text retry.
    private func acceptLocalWrite(for chat: Chat, document: DocumentReference, field: String,
                                  payload: [String: Any], enqueue: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        try Task.checkCancellation()
        let uid = chat.userId
        let chatID = chat.id
        guard auth.currentUserId == uid, keys.ownerID == uid,
              let expected = payload[field] as? NSDictionary else { throw LocalConversationError.unavailable }
        guard let fingerprint = LocalChatWriteReceipt.fingerprint(of: expected) else {
            throw LocalConversationError.writeNotAccepted
        }
        let receipt = try syncStatus.begin(accountID: uid, chatID: chatID,
                                          messageID: field == "text" ? document.documentID : nil, fingerprint: fingerprint)
        enqueue { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Cancellation/temporary shutdown does not prove that a persisted
                // mutation was rejected. Reconciliation handles ambiguous outcomes.
                if let error = error as NSError?, error.domain != FirestoreErrorDomain
                    || ![FirestoreErrorCode.permissionDenied, .invalidArgument, .notFound, .alreadyExists,
                         .failedPrecondition, .outOfRange].contains(where: { $0.rawValue == error.code }) {
                    if self.auth.currentUserId == uid { self.resumeSyncRecovery(for: uid) }
                    return
                }
                do {
                    try self.syncStatus.resolve(receipt, as: error == nil ? .confirmed : .rejected)
                } catch {
                    if self.auth.currentUserId == uid { self.resumeSyncRecovery(for: uid) }
                }
            }
        }
        let observed = try await document.getDocument(source: .cache)
        _ = try cipher(for: uid)
        guard let actual = observed.data()?[field] as? NSDictionary, expected.isEqual(actual) else {
            throw LocalConversationError.writeNotAccepted
        }
    }

    func chats() -> AsyncStream<[Chat]> {
        AsyncStream { continuation in
            guard let uid = self.auth.currentUserId else {
                continuation.yield([])
                continuation.finish()
                return
            }
            let listener = self.chatsRef
                .whereField("userId", isEqualTo: uid)
                .order(by: "lastMessageAt", descending: true)
                .addSnapshotListener { snapshot, error in
                    guard let snapshot else {
                        // Keep the stream alive; the listener recovers on the
                        // next good snapshot (see protocol stream convention).
                        Self.logger.error("""
                        chats listener error (chats where userId == \(uid, privacy: .private) \
                        order by lastMessageAt desc): \
                        \(error?.localizedDescription ?? "unknown", privacy: .public)
                        """)
                        return
                    }
                    guard let cipher = try? self.cipher(for: uid) else {
                        continuation.yield([]); return
                    }
                    let chats = snapshot.documents.compactMap {
                        Chat(documentId: $0.documentID, data: $0.data(), cipher: cipher)
                    }
                    if !snapshot.metadata.isFromCache {
                        for chat in chats where chat.kind == .voice {
                            self.retryPendingTranscript(chat: chat, cipher: cipher)
                        }
                    }
                    continuation.yield(chats)
                }
            continuation.onTermination = { _ in listener.remove() }
        }
    }

    func messages(chatId: String) -> AsyncStream<[ChatMessage]> {
        AsyncStream { continuation in
            guard let uid = auth.currentUserId else {
                continuation.yield([])
                continuation.finish()
                return
            }
            let listener = self.messagesRef(chatId: chatId)
                .order(by: "createdAt", descending: false)
                .addSnapshotListener { snapshot, error in
                    guard let snapshot else {
                        // Keep the stream alive; the listener recovers on the
                        // next good snapshot (see protocol stream convention).
                        Self.logger.error("""
                        messages listener error (chats/\(chatId, privacy: .private)/messages \
                        order by createdAt asc): \
                        \(error?.localizedDescription ?? "unknown", privacy: .public)
                        """)
                        return
                    }
                    guard let cipher = try? self.cipher(for: uid) else {
                        continuation.yield([]); return
                    }
                    var messages = snapshot.documents.compactMap {
                        ChatMessage(documentId: $0.documentID, data: $0.data(), cipher: cipher)
                    }
                    if let uid = self.auth.currentUserId,
                       let pending = try? self.pendingTurns(uid: uid, chatId: chatId, cipher: cipher) {
                        let saved = Set(messages.map(\.id))
                        messages += pending.filter { !saved.contains($0.id) }
                        messages.sort(by: ChatMessage.transcriptOrder)
                    }
                    continuation.yield(messages)
                }
            continuation.onTermination = { _ in listener.remove() }
        }
    }

    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let cipher = try cipher(for: uid)
        let chat = Chat(userId: uid, kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
        var data = try chat.firestoreData(cipher: cipher)
        let incarnation = GraphSourceRegistry.newIncarnation()
        data["graphSourceIncarnation"] = incarnation
        data["graphSourceGeneration"] = Int64(1)
        let batch = db.batch()
        batch.setData(data, forDocument: chatsRef.document(chat.id))
        batch.setData(GraphSourceRegistry.createFields(incarnation: incarnation),
                      forDocument: GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: chat.id))
        try await batch.commit()
        return chat
    }

    /// Fence new persona-memory writes before the source is removed.
    func markPersonaMemoryDeleting(chatID: String) async throws {
        guard isPersonaCollection, let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        _ = try cipher(for: uid)
        try await chatsRef.document(chatID).updateData(["personaMemoryDeleting": true])
        guard auth.currentUserId == uid else { throw LocalConversationError.unavailable }
    }

    func createPersonaChat(kind: ChatKind, title: String, persona: ChatPersona) async throws -> Chat {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let cipher = try cipher(for: uid)
        let chat = Chat(userId: uid, kind: kind, title: title, persona: persona)
        try await chatsRef.document(chat.id).setData(try chat.firestoreData(cipher: cipher))
        return chat
    }

    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let cipher = try cipher(for: uid)
        let chat = Chat(
            userId: uid, kind: .voice, title: title,
            interviewId: interviewId, interviewSection: section, interviewItem: item
        )
        var data = try chat.firestoreData(cipher: cipher)
        let incarnation = GraphSourceRegistry.newIncarnation()
        data["graphSourceIncarnation"] = incarnation
        data["graphSourceGeneration"] = Int64(1)
        let batch = db.batch()
        batch.setData(data, forDocument: chatsRef.document(chat.id))
        batch.setData(GraphSourceRegistry.createFields(incarnation: incarnation),
                      forDocument: GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: chat.id))
        try await batch.commit()
        return chat
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        var data: [String: Any] = [:]
        if let item { data["interviewItem"] = item }
        if sectionDone { data["interviewSectionDone"] = true }
        guard !data.isEmpty else { return }
        data["graphSourceGeneration"] = FieldValue.increment(Int64(1))
        let batch = db.batch()
        batch.updateData(data, forDocument: chatsRef.document(chatId))
        batch.updateData(GraphSourceRegistry.updateFields(deleted: false),
                         forDocument: GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: chatId))
        try await batch.commit()
    }

    func reserveRecordingKey(chatId: String, key: String) async throws {
        try await updateRecordingMetadata(chatId: chatId, fields: ["uploadingRecordingKeys": FieldValue.arrayUnion([key])])
    }

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        try await updateRecordingMetadata(chatId: chatId, fields: [
            "recordingPath": recordingPath, "recordingDurationSeconds": durationSeconds,
            "uploadingRecordingKeys": FieldValue.arrayRemove([recordingPath])
        ])
    }

    private func updateRecordingMetadata(chatId: String, fields: [String: Any]) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let ref = chatsRef.document(chatId)
        let registry = GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: chatId)
        let personaCollection = isPersonaCollection
        var updatedFields = fields
        if !personaCollection { updatedFields["graphSourceGeneration"] = FieldValue.increment(Int64(1)) }
        _ = try await db.runTransaction { transaction, errorPointer in
            do {
                let snapshot = try transaction.getDocument(ref)
                guard snapshot.exists, snapshot.data()?["deletingRecording"] as? Bool != true else {
                    throw RecordingSaveError.sourceDeleted
                }
                transaction.updateData(updatedFields, forDocument: ref)
                if !personaCollection {
                    transaction.updateData(GraphSourceRegistry.updateFields(deleted: false), forDocument: registry)
                }
            } catch {
                errorPointer?.pointee = error as NSError
            }
            return nil
        }
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        guard let uid = auth.currentUserId else { return ([], false) }
        let snapshot = try await chatsRef
            .whereField("userId", isEqualTo: uid)
            .order(by: "lastMessageAt", descending: true)
            .getDocuments()
        let cipher = try cipher(for: uid)
        let decoded = snapshot.documents.compactMap {
            Chat(documentId: $0.documentID, data: $0.data(), cipher: cipher)
        }
        let complete = !snapshot.metadata.isFromCache && decoded.count == snapshot.documents.count
        return (decoded, complete)
    }

    private func pendingFolder(uid: String, chatId: String) throws -> URL {
        func component(_ id: String) -> String {
            SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
            .appendingPathComponent("PendingVoiceTurns", isDirectory: true)
            .appendingPathComponent(component(uid), isDirectory: true)
            .appendingPathComponent(component(chatId), isDirectory: true)
    }

    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws {
        guard let uid = auth.currentUserId else { throw ConversationHistoryError.incomplete }
        let cipher = try cipher(for: uid)
        let dir = try pendingFolder(uid: uid, chatId: chatId)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = try JSONEncoder().encode(message)
        let field = try cipher.encrypt(payload.base64EncodedString(), context: "voice.pending." + chatId)
        let envelope = try JSONSerialization.data(withJSONObject: field.firestoreData)
        try envelope.write(to: dir.appendingPathComponent(message.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func pendingTurns(uid: String, chatId: String, cipher: FieldCipher) throws -> [ChatMessage] {
        let dir = try pendingFolder(uid: uid, chatId: chatId)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                           options: [.skipsHiddenFiles]).map { file in
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
            guard let field = EncryptedField(data: json),
                  let data = Data(base64Encoded: try cipher.decrypt(field, context: "voice.pending." + chatId))
            else { throw ConversationHistoryError.incomplete }
            let message = try JSONDecoder().decode(ChatMessage.self, from: data)
            guard message.id == file.lastPathComponent else { throw ConversationHistoryError.incomplete }
            return message
        }
    }

    /// Retry a pending cloud save even if the person only reopens the chat list.
    private func retryPendingTranscript(chat: Chat, cipher: FieldCipher) {
        let uid = chat.userId
        let chatId = chat.id
        guard let directory = try? pendingFolder(uid: uid, chatId: chatId),
              FileManager.default.fileExists(atPath: directory.path),
              replayingChats.insert(directory).inserted else { return }
        Task {
            defer { replayingChats.remove(directory) }
            do {
                for message in try pendingTurns(uid: uid, chatId: chatId, cipher: cipher)
                    .sorted(by: ChatMessage.transcriptOrder) {
                    guard auth.currentUserId == uid else { return }
                    let remote = try await messagesRef(chatId: chatId).document(message.id).getDocument(source: .server)
                    guard auth.currentUserId == uid else { return }
                    let file = directory.appendingPathComponent(message.id)
                    guard FileManager.default.fileExists(atPath: file.path) else { continue }
                    if remote.exists {
                        try FileManager.default.removeItem(at: file)
                    } else if chat.localModelID != nil {
                        try await appendLocalMessage(message, to: chat)
                    } else {
                        try await appendMessage(message, to: chatId)
                    }
                }
            } catch {
                Self.logger.notice("Pending voice transcript will retry after reconnection.")
            }
        }
    }

    func clearPendingTranscript(chatId: String) throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let dir = try pendingFolder(uid: uid, chatId: chatId)
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }

    // A server read can still contain local, unacknowledged changes to a parent.
    static func permitsHostedHistory(parent: [String: Any], owner: String, hasPendingWrites: Bool) -> Bool {
        !hasPendingWrites && parent["userId"] as? String == owner && parent["localModelID"] == nil
    }

    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage] {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { throw ConversationHistoryError.incomplete }
        let sessionIds: [String]
        if let interviewId {
            let result = try await chatsRef.whereField("userId", isEqualTo: uid)
                .whereField("interviewId", isEqualTo: interviewId).getDocuments(source: .server)
            let sessions = try result.documents.compactMap { doc -> Chat? in
                let data = doc.data()
                guard data["localModelID"] == nil else { return nil }
                guard Self.permitsHostedHistory(parent: data, owner: uid, hasPendingWrites: doc.metadata.hasPendingWrites),
                      let chat = Chat(documentId: doc.documentID, data: data, cipher: cipher),
                      chat.interviewId == interviewId else { throw ConversationHistoryError.incomplete }
                return chat
            }
            guard sessions.contains(where: { $0.id == chatId }) else { throw ConversationHistoryError.incomplete }
            sessionIds = sessions.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }.map(\.id)
        } else {
            let parent = try await chatsRef.document(chatId).getDocument(source: .server)
            guard let data = parent.data(),
                  Self.permitsHostedHistory(parent: data, owner: uid, hasPendingWrites: parent.metadata.hasPendingWrites)
            else { throw ConversationHistoryError.incomplete }
            sessionIds = [chatId]
        }
        var history: [ChatMessage] = []
        for id in sessionIds {
            let snapshot = try await messagesRef(chatId: id).getDocuments(source: .server)
            var turns = try snapshot.documents.map { doc in
                guard let message = ChatMessage(documentId: doc.documentID, data: doc.data(), cipher: cipher)
                else { throw ConversationHistoryError.incomplete }
                return message
            }
            // Replay finalized local turns after a crash or a failed network write.
            let knownIds = Set(turns.map(\.id))
            for pending in try pendingTurns(uid: uid, chatId: id, cipher: cipher).sorted(by: { $0.createdAt < $1.createdAt }) {
                guard auth.currentUserId == uid else { throw ConversationHistoryError.incomplete }
                if !knownIds.contains(pending.id) {
                    try await appendMessage(pending, to: id)
                    turns.append(pending)
                } else {
                    let file = try pendingFolder(uid: uid, chatId: id).appendingPathComponent(pending.id)
                    try? FileManager.default.removeItem(at: file)
                }
            }
            turns.sort(by: ChatMessage.transcriptOrder)
            history += turns
        }
        guard auth.currentUserId == uid else { throw ConversationHistoryError.incomplete }
        return history
    }

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        guard let uid = auth.currentUserId else { return [] }
        let snapshot = try await messagesRef(chatId: chatId)
            .order(by: "createdAt", descending: false)
            .getDocuments()
        let cipher = try cipher(for: uid)
        var messages = snapshot.documents.compactMap {
            ChatMessage(documentId: $0.documentID, data: $0.data(), cipher: cipher)
        }
        if let uid = auth.currentUserId {
            let known = Set(messages.map(\.id))
            messages += try pendingTurns(uid: uid, chatId: chatId, cipher: cipher).filter { !known.contains($0.id) }
        }
        return messages.sorted(by: ChatMessage.transcriptOrder)
    }

    func appendMessage(_ message: ChatMessage, to chatId: String) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let cipher = try cipher(for: uid)
        let batch = db.batch()
        batch.setData(try message.firestoreData(cipher: cipher), forDocument: messagesRef(chatId: chatId).document(message.id))
        var fields: [String: Any] = ["lastMessageAt": Timestamp(date: message.createdAt)]
        if !isPersonaCollection {
            fields["graphSourceGeneration"] = FieldValue.increment(Int64(1))
            batch.updateData(GraphSourceRegistry.updateFields(deleted: false),
                             forDocument: GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: chatId))
        }
        batch.updateData(fields, forDocument: chatsRef.document(chatId))
        try await batch.commit()
        let pending = try pendingFolder(uid: uid, chatId: chatId).appendingPathComponent(message.id)
        if FileManager.default.fileExists(atPath: pending.path) { try FileManager.default.removeItem(at: pending) }
    }

    func updateChatTitle(id: String, title: String) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let cipher = try cipher(for: uid)
        let sealed = try cipher.encrypt(title, context: "chats.title").firestoreData
        var fields: [String: Any] = ["title": sealed]
        let batch = db.batch()
        if !isPersonaCollection {
            fields["graphSourceGeneration"] = FieldValue.increment(Int64(1))
            batch.updateData(GraphSourceRegistry.updateFields(deleted: false),
                             forDocument: GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: id))
        }
        batch.updateData(fields, forDocument: chatsRef.document(id))
        try await batch.commit()
    }

    /// The parent read retries concurrent changes during the transaction and
    /// advances both parent and registry generations atomically while deleting
    /// each message page. Missing parents permit cleanup only where rules authorize it.
    func deleteMessagePage(parent: DocumentReference, references: [DocumentReference]) async throws {
        guard !references.isEmpty, references.count <= 250,
              references.allSatisfy({ $0.parent.parent?.path == parent.path }) else {
            throw LocalConversationError.unavailable
        }
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        if isPersonaCollection {
            let batch = db.batch()
            references.forEach { batch.deleteDocument($0) }
            try await batch.commit()
            return
        }
        let registry = GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: parent.documentID)
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(parent)
                if snapshot.exists {
                    transaction.updateData(["graphSourceGeneration": FieldValue.increment(Int64(1))], forDocument: parent)
                    transaction.updateData(GraphSourceRegistry.updateFields(deleted: false), forDocument: registry)
                }
                for reference in references { transaction.deleteDocument(reference) }
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
    }

    func deleteChat(id: String) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        // A sitting can be deleted from the reader as soon as the call ends,
        // while the recorder is still finalizing and uploading on this phone.
        await LocalVoiceCallService.waitForRecordingSave(chatId: id)
        let ref = chatsRef.document(id)
        let registry = GraphSourceRegistry.chatDocument(db: db, uid: uid, chatId: id)
        let personaCollection = isPersonaCollection
        let result = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(ref)
                guard let data = snapshot.data(), data["interviewId"] is String else { return [] as [String] }
                var fields: [String: Any] = ["deletingRecording": true]
                if !personaCollection { fields["graphSourceGeneration"] = FieldValue.increment(Int64(1)) }
                transaction.updateData(fields, forDocument: ref)
                if !personaCollection { transaction.updateData(GraphSourceRegistry.updateFields(deleted: false), forDocument: registry) }
                let storedKeys = ["recordingPath", "pendingRecordingKey"].compactMap { data[$0] as? String }
                return storedKeys + (data["uploadingRecordingKeys"] as? [String] ?? [])
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        // Keep the document, all its keys and its transcript on media failure.
        // Deleting an already-removed object succeeds when a retry is required.
        for key in Set(result as? [String] ?? []) {
            try await media.removeRecording(s3Key: key)
        }
        while true {
            let page = try await messagesRef(chatId: id).limit(to: 250).getDocuments(source: .server)
            if page.documents.isEmpty { break }
            try await deleteMessagePage(parent: ref, references: page.documents.map(\.reference))
            if page.documents.count < 250 { break }
        }
        try clearPendingTranscript(chatId: id)
        let batch = db.batch()
        batch.deleteDocument(ref)
        if !personaCollection { batch.updateData(GraphSourceRegistry.updateFields(deleted: true), forDocument: registry) }
        try await batch.commit()
    }
}

enum RecordingSaveError: Int, CustomNSError {
    case sourceDeleted = 1

    static var errorDomain: String { "ArgoRecordingSave" }
    var errorCode: Int { rawValue }

    static func wasDeleted(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == errorDomain { return nsError.code == sourceDeleted.rawValue }
        // An already-deleted chat has no owner field, so the client rules can
        // refuse the read before the transaction can report a missing document.
        return nsError.domain == FirestoreErrorDomain &&
            (nsError.code == FirestoreErrorCode.notFound.rawValue ||
             nsError.code == FirestoreErrorCode.permissionDenied.rawValue)
    }
}
