import Foundation

/// Read/write access to chats (`chats/{chatId}` + `messages` subcollection).
@MainActor
protocol ChatRepository: LocalChatStoring {

    /// Live-updating list of the user's chats, most recent activity first.
    ///
    /// Streams never throw: backend errors are logged and the stream stays
    /// silent until the next good snapshot. Streams capture the user at
    /// creation and must be re-created on auth changes.
    func chats() -> AsyncStream<[Chat]>

    /// Live-updating message history for one chat, oldest first.
    ///
    /// Streams never throw: backend errors are logged and the stream stays
    /// silent until the next good snapshot. Streams capture the user at
    /// creation and must be re-created on auth changes.
    func messages(chatId: String) -> AsyncStream<[ChatMessage]>

    /// Create a new chat owned by the current user. Pass `journalId`/`journalTitle`
    /// to anchor the chat to a specific entry, or `mirrorId` for a Mirror reflection.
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

    /// Persist the combined encrypted voice-call recording path and duration on the chat.
    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws

    /// One-shot fetch of all chats plus whether the snapshot was confirmed by the server.
    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool)

    /// One-shot fetch of all messages for one chat, oldest first.
    func fetchMessages(chatId: String) async throws -> [ChatMessage]
}

extension ChatRepository {
    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        for await list in chats() {
            return (list, false)
        }
        return ([], false)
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

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {}

    /// Convenience for callers that don't need journal context.
    func createChat(kind: ChatKind, title: String) async throws -> Chat {
        try await createChat(kind: kind, title: title, journalId: nil, journalTitle: nil)
    }
}
