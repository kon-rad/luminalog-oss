import Foundation

/// Routes persona conversations to their own Firestore collection
/// (`personaChats${PersonaConfig.collectionSuffix}`) and everything else to the
/// existing chat repository, untouched.
///
/// Persona chats are encrypted exactly like `chats` because the persona side is a
/// second `FirestoreChatRepository` with a different collection name. They bypass
/// the semantic indexer on purpose: persona conversation must not become journal
/// memory. `chats()` and `fetchAllChatsWithSource()` stay normal-chat-only, so the
/// streak, memory and prior-session code never sees a persona chat.
@MainActor
final class PersonaChatRepository: ChatRepository {

    private let standard: ChatRepository
    private let persona: ChatRepository
    /// Ids known to live in the persona collection. Filled by creation, the persona
    /// stream and `cachedChat`, which every screen calls before touching a chat by id.
    private var personaIDs: Set<String> = []
    var beforePersonaDelete: (@MainActor (Chat) async throws -> Void)?

    init(standard: ChatRepository, persona: ChatRepository) {
        self.standard = standard
        self.persona = persona
    }

    private func repository(for chatId: String) -> ChatRepository {
        personaIDs.contains(chatId) ? persona : standard
    }

    private func repository(for chat: Chat) -> ChatRepository {
        chat.persona != nil || personaIDs.contains(chat.id) ? persona : standard
    }

    // MARK: - Persona

    func personaChats() -> AsyncStream<[Chat]> {
        let source = persona.chats()
        return AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                for await list in source {
                    guard !Task.isCancelled else { break }
                    self?.personaIDs.formUnion(list.map(\.id))
                    continuation.yield(list)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func fetchPersonaChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        let result = try await persona.fetchAllChatsWithSource()
        personaIDs.formUnion(result.chats.map(\.id))
        return result
    }

    func createPersonaChat(kind: ChatKind, title: String, persona chatPersona: ChatPersona) async throws -> Chat {
        let chat = try await persona.createPersonaChat(kind: kind, title: title, persona: chatPersona)
        personaIDs.insert(chat.id)
        return chat
    }

    // MARK: - Reads

    func cachedSessionExcerpts(for chat: Chat, matching query: String) async throws -> [String] {
        try await repository(for: chat).cachedSessionExcerpts(for: chat, matching: query)
    }

    func cachedChat(id: String) async throws -> Chat {
        if personaIDs.contains(id) { return try await persona.cachedChat(id: id) }
        do {
            return try await standard.cachedChat(id: id)
        } catch {
            guard let found = try? await persona.cachedChat(id: id) else { throw error }
            personaIDs.insert(id)
            return found
        }
    }

    func cachedMessages(for chat: Chat) async throws -> [ChatMessage] {
        try await repository(for: chat).cachedMessages(for: chat)
    }

    func chats() -> AsyncStream<[Chat]> { standard.chats() }

    func messages(chatId: String) -> AsyncStream<[ChatMessage]> {
        repository(for: chatId).messages(chatId: chatId)
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        try await standard.fetchAllChatsWithSource()
    }

    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage] {
        try await repository(for: chatId).conversationHistory(chatId: chatId, interviewId: interviewId)
    }

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        try await repository(for: chatId).fetchMessages(chatId: chatId)
    }

    // MARK: - Writes

    func createLocalChat(_ chat: Chat) async throws { try await standard.createLocalChat(chat) }

    func appendLocalMessage(_ message: ChatMessage, to chat: Chat) async throws {
        try await repository(for: chat).appendLocalMessage(message, to: chat)
    }

    func updateLocalTitle(_ title: String, for chat: Chat) async throws {
        try await repository(for: chat).updateLocalTitle(title, for: chat)
    }

    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat {
        try await standard.createChat(kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
    }

    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        try await standard.createInterviewChat(title: title, interviewId: interviewId, section: section, item: item)
    }

    func appendMessage(_ message: ChatMessage, to chatId: String) async throws {
        try await repository(for: chatId).appendMessage(message, to: chatId)
    }

    func updateChatTitle(id: String, title: String) async throws {
        try await repository(for: id).updateChatTitle(id: id, title: title)
    }

    func deleteChat(id: String) async throws {
        let chat = try await cachedChat(id: id)
        if chat.persona != nil {
            if let firestore = persona as? FirestoreChatRepository { try await firestore.markPersonaMemoryDeleting(chatID: id) }
            try await beforePersonaDelete?(chat)
        }
        try await repository(for: id).deleteChat(id: id)
        personaIDs.remove(id)
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        try await standard.updateInterviewProgress(chatId: chatId, item: item, sectionDone: sectionDone)
    }

    func reserveRecordingKey(chatId: String, key: String) async throws {
        try await repository(for: chatId).reserveRecordingKey(chatId: chatId, key: key)
    }

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        try await repository(for: chatId).updateRecording(chatId: chatId, recordingPath: recordingPath, durationSeconds: durationSeconds)
    }

    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws {
        try repository(for: chatId).stageVoiceTurn(message, chatId: chatId)
    }

    // Exposed for tests.
    var knownPersonaChatIDs: Set<String> { personaIDs }
}
