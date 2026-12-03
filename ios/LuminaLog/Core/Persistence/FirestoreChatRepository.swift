import Foundation
import OSLog
import FirebaseFirestore

/// `ChatRepository` backed by `chats/{chatId}` and its `messages`
/// subcollection (spec §3).
@MainActor
final class FirestoreChatRepository: ChatRepository {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "firestore")

    private let db: Firestore
    private let auth: AuthService
    private let keys: UserKeyStore
    let syncStatus: LocalChatSyncStatus

    init(auth: AuthService, keys: UserKeyStore, db: Firestore = .firestore(), syncStatus: LocalChatSyncStatus? = nil) {
        self.auth = auth
        self.keys = keys
        self.syncStatus = syncStatus ?? LocalChatSyncStatus()
        self.db = db
    }

    private var chatsRef: CollectionReference {
        db.collection("chats")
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
        let data = try chat.firestoreData(cipher: cipher(for: chat.userId))
        let parent = chatsRef.document(chat.id)
        try await acceptLocalWrite(for: chat, document: parent, field: "title", payload: data) { completion in
            parent.setData(data, completion: completion)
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
        batch.updateData(["lastMessageAt": Timestamp(date: message.createdAt)], forDocument: chatsRef.document(chat.id))
        try await acceptLocalWrite(for: chat, document: target, field: "text", payload: data) { completion in
            batch.commit(completion: completion)
        }
    }

    func updateLocalTitle(_ title: String, for chat: Chat) async throws {
        let keyGeneration = keys.generation
        _ = try await requireLocalChat(chat)
        guard keys.generation == keyGeneration else { throw CancellationError() }
        let sealed = try cipher(for: chat.userId).encrypt(title, context: "chats.title").firestoreData
        let target = chatsRef.document(chat.id)
        let data: [String: Any] = ["title": sealed]
        try await acceptLocalWrite(for: chat, document: target, field: "title", payload: data) { completion in
            target.updateData(data, completion: completion)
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
        let path = document.path
        enqueue { [syncStatus] error in
            let rejected = error != nil
            Task { @MainActor in
                syncStatus.recordCompletion(accountID: uid, chatID: chatID, documentPath: path, rejected: rejected)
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
                    let messages = snapshot.documents.compactMap {
                        ChatMessage(documentId: $0.documentID, data: $0.data(), cipher: cipher)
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
        try await chatsRef.document(chat.id).setData(try chat.firestoreData(cipher: cipher))
        return chat
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        var data: [String: Any] = [:]
        if let item { data["interviewItem"] = item }
        if sectionDone { data["interviewSectionDone"] = true }
        guard !data.isEmpty else { return }
        try await chatsRef.document(chatId).updateData(data)
    }

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        try await chatsRef.document(chatId).updateData([
            "recordingPath": recordingPath,
            "recordingDurationSeconds": durationSeconds
        ])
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

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        guard let uid = auth.currentUserId else { return [] }
        let snapshot = try await messagesRef(chatId: chatId)
            .order(by: "createdAt", descending: false)
            .getDocuments()
        let cipher = try cipher(for: uid)
        return snapshot.documents.compactMap {
            ChatMessage(documentId: $0.documentID, data: $0.data(), cipher: cipher)
        }
    }

    func appendMessage(_ message: ChatMessage, to chatId: String) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let cipher = try cipher(for: uid)
        let batch = db.batch()
        batch.setData(try message.firestoreData(cipher: cipher), forDocument: messagesRef(chatId: chatId).document(message.id))
        batch.updateData(
            ["lastMessageAt": Timestamp(date: message.createdAt)],
            forDocument: chatsRef.document(chatId)
        )
        try await batch.commit()
    }

    func updateChatTitle(id: String, title: String) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let cipher = try cipher(for: uid)
        let sealed = try cipher.encrypt(title, context: "chats.title").firestoreData
        try await chatsRef.document(id).updateData(["title": sealed])
    }

    func deleteChat(id: String) async throws {
        // Delete messages in pages, then the chat doc. (A proxy-side cascade
        // can replace this if message counts grow large.)
        while true {
            let page = try await messagesRef(chatId: id).limit(to: 250).getDocuments()
            if page.documents.isEmpty { break }
            let batch = db.batch()
            page.documents.forEach { batch.deleteDocument($0.reference) }
            try await batch.commit()
            if page.documents.count < 250 { break }
        }
        try await chatsRef.document(id).delete()
    }
}
