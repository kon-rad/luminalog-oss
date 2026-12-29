import Foundation

enum ChatWindow {
    case page(before: String?)
    case today(TimeZone)
    case single(String)
}

struct ChatPage {
    let chats: [Chat]
    let next: String?
}

/// Read/write access to chats (`chats/{chatId}` + `messages` subcollection).
@MainActor
protocol ChatRepository {

    /// Live-updating list of the user's chats, most recent activity first.
    ///
    /// Streams never throw: backend errors are logged and the stream stays
    /// silent until the next good snapshot. Streams capture the user at
    /// creation and must be re-created on auth changes.
    func chats() -> AsyncStream<[Chat]>
    func window(_ scope: ChatWindow) -> AsyncStream<ChatPage>

    /// Live-updating message history for one chat, oldest first.
    ///
    /// Streams never throw: backend errors are logged and the stream stays
    /// silent until the next good snapshot. Streams capture the user at
    /// creation and must be re-created on auth changes.
    func messages(chatId: String) -> AsyncStream<[ChatMessage]>

    /// Create a new chat owned by the current user. Pass `journalId`/`journalTitle`
    /// to anchor the chat to a specific entry, or `mirrorId` for a Mirror reflection.
    func createCompanionChat(kind: ChatKind, name: String, personaId: String, sharing: Bool, save: Bool, journalId: String?, journalTitle: String?) async throws -> Chat
    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat

    /// Append a message and advance the chat's `lastMessageAt`.
    func appendMessage(_ message: ChatMessage, to chatId: String) async throws

    /// Rename a chat (e.g. titling a new chat after its first user message).
    func updateChatTitle(id: String, title: String) async throws

    /// Delete a chat and its messages.
    func deleteChat(id: String) async throws

    /// Create the voice chat for one sitting of a Life Story Interview.
    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat

    /// Record how far an interview sitting has got. `item` nil leaves the last
    /// question unchanged.
    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws

    /// Make a minted key recoverable before recording upload begins.
    func reserveRecordingKey(chatId: String, key: String) async throws

    /// Persist the combined encrypted voice-call recording path and duration on the chat.
    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws

    /// One-shot fetch of all chats plus whether the snapshot was confirmed by the server.
    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool)

    /// Save the completed vault call with all turns and optional audio.
    func finishLiveCall(_ chat: Chat, recording: VoiceCallRecording?) async throws

    /// Stage a finalized spoken turn on disk before acknowledging it to the caller.
    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws

    func fetchChat(id: String) async throws -> Chat?
    func prepareHostedChat(chatId: String) async throws

    /// A verified history for hosted inference. An interview includes its earlier hosted sittings.
    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage]

    /// One-shot fetch of all messages for one chat, oldest first.
    func messageCount(chatId: String) async throws -> Int
    func fetchMessages(chatId: String) async throws -> [ChatMessage]
}

enum ConversationHistoryError: LocalizedError {
    case incomplete
    case pendingSync
    var errorDescription: String? {
        if case .pendingSync = self {
            return "This chat is still syncing. Check your connection and retry in this conversation."
        }
        return "The full conversation could not be restored. Unlock your journal and check your connection, then try again."
    }
}

extension ChatRepository {
    func fetchChat(id: String) async throws -> Chat? {
        try await fetchAllChatsWithSource().chats.first { $0.id == id }
    }

    func prepareHostedChat(chatId: String) async throws {}

    func createCompanionChat(kind: ChatKind, name: String, personaId: String,
                             sharing: Bool, save: Bool) async throws -> Chat {
        try await createCompanionChat(kind: kind, name: name, personaId: personaId,
                                      sharing: sharing, save: save, journalId: nil, journalTitle: nil)
    }

    func createCompanionChat(kind: ChatKind, name: String, personaId: String, sharing: Bool, save: Bool, journalId: String?, journalTitle: String?) async throws -> Chat {
        throw AIServiceError.unavailable
    }

    func finishLiveCall(_ chat: Chat, recording: VoiceCallRecording?) async throws {
        throw ConversationHistoryError.incomplete
    }

    // Legacy repositories already supply a complete snapshot.
    func window(_ scope: ChatWindow) -> AsyncStream<ChatPage> {
        AsyncStream { continuation in
            let task = Task { @MainActor in
                for await chats in self.chats() {
                    continuation.yield(ChatPage(chats: chats, next: nil))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws {}

    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage] {
        let (all, complete) = try await fetchAllChatsWithSource()
        guard complete, let current = all.first(where: { $0.id == chatId }) else {
            throw ConversationHistoryError.incomplete
        }
        guard let interviewId else { return try await fetchMessages(chatId: chatId) }
        guard current.interviewId == interviewId else { throw ConversationHistoryError.incomplete }
        let sessions = all.filter { $0.userId == current.userId && $0.interviewId == interviewId }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        var result: [ChatMessage] = []
        for session in sessions { result += try await fetchMessages(chatId: session.id) }
        return result
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        for await list in chats() {
            return (list, false)
        }
        return ([], false)
    }

    func messageCount(chatId: String) async throws -> Int {
        try await fetchMessages(chatId: chatId).count
    }

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        for await list in messages(chatId: chatId) {
            return list
        }
        return []
    }

    /// Convenience for callers that anchor to an entry but not a Mirror reflection.
    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?) async throws -> Chat {
        try await createChat(kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: nil)
    }

    /// Default for repositories that do not store interview progress (test
    /// fakes): a plain voice chat.
    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        try await createChat(kind: .voice, title: title)
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {}

    func reserveRecordingKey(chatId: String, key: String) async throws {}

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {}

    /// Convenience for callers that don't need journal context.
    func createChat(kind: ChatKind, title: String) async throws -> Chat {
        try await createChat(kind: kind, title: title, journalId: nil, journalTitle: nil)
    }
}
