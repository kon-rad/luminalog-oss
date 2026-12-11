import Foundation

/// In-memory `ChatRepository` for demo mode and tests.
@MainActor
final class MockChatRepository: ChatRepository {

    private var chatStore: [Chat]
    private var messageStore: [String: [ChatMessage]]

    private var chatContinuations: [UUID: AsyncStream<[Chat]>.Continuation] = [:]
    private var messageContinuations: [UUID: (chatId: String, continuation: AsyncStream<[ChatMessage]>.Continuation)] = [:]

    init(
        chats: [Chat] = MockData.chats,
        messages: [String: [ChatMessage]] = MockData.chatMessages
    ) {
        chatStore = chats.sorted { $0.lastMessageAt > $1.lastMessageAt }
        messageStore = messages.mapValues { $0.sorted { $0.createdAt < $1.createdAt } }
    }

    // MARK: - ChatRepository

    func cachedChat(id: String) async throws -> Chat {
        guard let chat = chatStore.first(where: { $0.id == id }) else { throw LocalConversationError.unavailable }
        return chat
    }

    func cachedMessages(for chat: Chat) async throws -> [ChatMessage] {
        _ = try await requireLocalChat(chat)
        return messageStore[chat.id] ?? []
    }

    func createLocalChat(_ chat: Chat) async throws {
        guard chat.localModelID != nil else { throw LocalConversationError.unavailable }
        chatStore.insert(chat, at: 0)
        messageStore[chat.id] = []
        broadcastChats()
    }

    func appendLocalMessage(_ message: ChatMessage, to chat: Chat) async throws {
        _ = try await requireLocalChat(chat)
        messageStore[chat.id]?.removeAll { $0.id == message.id }
        try await appendMessage(message, to: chat.id)
    }

    func updateLocalTitle(_ title: String, for chat: Chat) async throws {
        _ = try await requireLocalChat(chat)
        try await updateChatTitle(id: chat.id, title: title)
    }

    func chats() -> AsyncStream<[Chat]> {
        AsyncStream { continuation in
            let key = UUID()
            chatContinuations[key] = continuation
            continuation.onTermination = { [weak self] _ in
                // onTermination runs off the main actor; hop back before
                // touching main-actor state.
                Task { @MainActor in
                    self?.chatContinuations[key] = nil
                }
            }
            continuation.yield(chatStore)
        }
    }

    func messages(chatId: String) -> AsyncStream<[ChatMessage]> {
        AsyncStream { continuation in
            let key = UUID()
            messageContinuations[key] = (chatId, continuation)
            continuation.onTermination = { [weak self] _ in
                // onTermination runs off the main actor; hop back before
                // touching main-actor state.
                Task { @MainActor in
                    self?.messageContinuations[key] = nil
                }
            }
            continuation.yield(messageStore[chatId] ?? [])
        }
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        (chatStore, true)
    }

    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat {
        let chat = Chat(userId: MockData.userId, kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
        chatStore.insert(chat, at: 0)
        messageStore[chat.id] = []
        broadcastChats()
        return chat
    }

    func createPersonaChat(kind: ChatKind, title: String, persona: ChatPersona) async throws -> Chat {
        let chat = Chat(userId: MockData.userId, kind: kind, title: title, persona: persona)
        chatStore.insert(chat, at: 0)
        messageStore[chat.id] = []
        broadcastChats()
        return chat
    }

    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        let chat = Chat(
            userId: MockData.userId, kind: .voice, title: title,
            interviewId: interviewId, interviewSection: section, interviewItem: item
        )
        chatStore.insert(chat, at: 0)
        messageStore[chat.id] = []
        broadcastChats()
        return chat
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        guard let index = chatStore.firstIndex(where: { $0.id == chatId }) else { return }
        if let item { chatStore[index].interviewItem = item }
        if sectionDone { chatStore[index].interviewSectionDone = true }
        broadcastChats()
    }

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        guard let index = chatStore.firstIndex(where: { $0.id == chatId }) else { return }
        chatStore[index].recordingPath = recordingPath
        chatStore[index].recordingDurationSeconds = durationSeconds
        broadcastChats()
    }

    func appendMessage(_ message: ChatMessage, to chatId: String) async throws {
        messageStore[chatId, default: []].append(message)
        if let index = chatStore.firstIndex(where: { $0.id == chatId }) {
            chatStore[index].lastMessageAt = message.createdAt
            chatStore.sort { $0.lastMessageAt > $1.lastMessageAt }
        }
        broadcastMessages(chatId: chatId)
        broadcastChats()
    }

    func updateChatTitle(id: String, title: String) async throws {
        guard let index = chatStore.firstIndex(where: { $0.id == id }) else { return }
        chatStore[index].title = title
        broadcastChats()
    }

    func deleteChat(id: String) async throws {
        chatStore.removeAll { $0.id == id }
        messageStore[id] = nil
        broadcastMessages(chatId: id)
        broadcastChats()
    }

    // MARK: - Broadcast

    private func broadcastChats() {
        for continuation in chatContinuations.values {
            continuation.yield(chatStore)
        }
    }

    private func broadcastMessages(chatId: String) {
        for (_, value) in messageContinuations where value.chatId == chatId {
            value.continuation.yield(messageStore[chatId] ?? [])
        }
    }
}
