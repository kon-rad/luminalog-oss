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

    private let media: MediaUploader
    let collectionName = "chats"

    init(auth: AuthService, keys: UserKeyStore, media: MediaUploader, db: Firestore = .firestore()) {
        self.media = media
        self.auth = auth
        self.keys = keys
        self.db = db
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
            throw AuthServiceError.notSignedIn
        }
        return cipher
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

    func createCompanionChat(kind: ChatKind, name: String, personaId: String, sharing: Bool, save: Bool) async throws -> Chat {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let prefix = save ? "companion-" : "temporary-companion-"
        var chat = Chat(id: prefix + UUID().uuidString.lowercased(), userId: uid, kind: kind, title: name)
        chat.personaId = personaId
        chat.companionSharing = sharing
        guard save else { return chat }
        try await chatsRef.document(chat.id).setData(try chat.firestoreData(cipher: cipher(for: uid)))
        return chat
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
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        var data: [String: Any] = [:]
        if let item { data["interviewItem"] = item }
        if sectionDone { data["interviewSectionDone"] = true }
        guard !data.isEmpty else { return }
        try await chatsRef.document(chatId).updateData(data)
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
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        let ref = chatsRef.document(chatId)
        _ = try await db.runTransaction { transaction, errorPointer in
            do {
                let snapshot = try transaction.getDocument(ref)
                guard snapshot.exists, snapshot.data()?["deletingRecording"] as? Bool != true else {
                    throw RecordingSaveError.sourceDeleted
                }
                transaction.updateData(fields, forDocument: ref)
            } catch {
                errorPointer?.pointee = error as NSError
            }
            return nil
        }
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        guard let uid = auth.currentUserId else { return ([], false) }
        // The server is asked at most once per gate window (see `ServerReadGate`).
        let key = "chats:" + uid
        let wasFresh = ServerReadGate.shared.isFresh(key)
        let snapshot = try await chatsRef
            .whereField("userId", isEqualTo: uid)
            .order(by: "lastMessageAt", descending: true)
            .getDocuments(source: wasFresh ? .cache : .default)
        if !snapshot.metadata.isFromCache { ServerReadGate.shared.confirm(key) }
        let cipher = try cipher(for: uid)
        let decoded = snapshot.documents.compactMap {
            Chat(documentId: $0.documentID, data: $0.data(), cipher: cipher)
        }
        let complete = (wasFresh || !snapshot.metadata.isFromCache) && decoded.count == snapshot.documents.count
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
        !hasPendingWrites && parent["userId"] as? String == owner
    }

    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage] {
        guard let uid = auth.currentUserId, let cipher = keys.currentCipher else { throw ConversationHistoryError.incomplete }
        let sessionIds: [String]
        if let interviewId {
            let result = try await chatsRef.whereField("userId", isEqualTo: uid)
                .whereField("interviewId", isEqualTo: interviewId).getDocuments(source: .server)
            let sessions = try result.documents.compactMap { doc -> Chat? in
                let data = doc.data()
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
        // Messages are append-only and new ones are written on this device, so a
        // chat is re-read from the server at most once per messages window.
        let key = "messages:" + uid + ":" + chatId
        let source = ServerReadGate.shared.source(for: key, window: ServerReadGate.messagesWindow)
        let snapshot = try await messagesRef(chatId: chatId)
            .order(by: "createdAt", descending: false)
            .getDocuments(source: source)
        if !snapshot.metadata.isFromCache { ServerReadGate.shared.confirm(key) }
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
        batch.updateData(["lastMessageAt": Timestamp(date: message.createdAt)], forDocument: chatsRef.document(chatId))
        try await batch.commit()
        let pending = try pendingFolder(uid: uid, chatId: chatId).appendingPathComponent(message.id)
        if FileManager.default.fileExists(atPath: pending.path) { try FileManager.default.removeItem(at: pending) }
    }

    func updateChatTitle(id: String, title: String) async throws {
        guard let uid = auth.currentUserId else { throw AuthServiceError.notSignedIn }
        let cipher = try cipher(for: uid)
        let sealed = try cipher.encrypt(title, context: "chats.title").firestoreData
        try await chatsRef.document(id).updateData(["title": sealed])
    }

    func deleteMessagePage(parent: DocumentReference, references: [DocumentReference]) async throws {
        guard !references.isEmpty, references.count <= 250,
              references.allSatisfy({ $0.parent.parent?.path == parent.path }) else {
            throw ConversationHistoryError.incomplete
        }
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        let batch = db.batch()
        references.forEach { batch.deleteDocument($0) }
        try await batch.commit()
    }

    func deleteChat(id: String) async throws {
        guard auth.currentUserId != nil else { throw AuthServiceError.notSignedIn }
        // A sitting can be deleted from the reader as soon as the call ends,
        // while the recorder is still finalizing and uploading on this phone.
        await LocalVoiceCallService.waitForRecordingSave(chatId: id)
        let ref = chatsRef.document(id)
        let result = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(ref)
                guard let data = snapshot.data(), data["interviewId"] is String else { return [] as [String] }
                transaction.updateData(["deletingRecording": true], forDocument: ref)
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
        try await ref.delete()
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
