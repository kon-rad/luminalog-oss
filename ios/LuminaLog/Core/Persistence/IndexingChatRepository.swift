import Foundation
import OSLog

private let chatIndexLog = Logger(subsystem: "com.konradgnat.luminalog", category: "chat-indexing")

/// A `ChatRepository` decorator that keeps the server-backed semantic index
/// in sync with text chats and voice calls: after messages are appended it
/// indexes the conversation under a `"chat:<id>"` vector ID, and on delete
/// it purges those vectors.
///
/// Mirrors `IndexingJournalRepository`: every method forwards to `base` first
/// and returns its result unchanged; indexing is fire-and-forget and gated on
/// `DevFlags.aiModel1` so an indexing failure never blocks or disrupts a chat
/// or live voice call.
@MainActor
final class IndexingChatRepository: ChatRepository {

    nonisolated static let vectorPrefix = "chat:"

    nonisolated static func vectorId(for chatId: String) -> String {
        "\(vectorPrefix)\(chatId)"
    }

    nonisolated static func chatId(from vectorId: String) -> String? {
        guard vectorId.hasPrefix(vectorPrefix) else { return nil }
        let raw = String(vectorId.dropFirst(vectorPrefix.count))
        return raw.isEmpty ? nil : raw
    }

    /// Formats a chat's messages into a deterministic transcript for chunking and
    /// semantic indexing. Both indexing and RAG snippet resolution call this so
    /// chunk indices always match.
    nonisolated static func formatForIndexing(_ messages: [ChatMessage]) -> String {
        messages
            .sorted { $0.createdAt < $1.createdAt }
            .compactMap { msg -> String? in
                let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let speaker = msg.role == .user ? "User" : "Argo"
                return "\(speaker): \(trimmed)"
            }
            .joined(separator: "\n")
    }

    private let base: ChatRepository
    private let coordinator: SemanticIndexCoordinating

    init(base: ChatRepository, coordinator: SemanticIndexCoordinating) {
        self.base = base
        self.coordinator = coordinator
    }

    // MARK: - Reads (pure pass-through)

    func window(_ scope: ChatWindow) -> AsyncStream<ChatPage> {
        base.window(scope)
    }

    func chats() -> AsyncStream<[Chat]> {
        base.chats()
    }

    func messages(chatId: String) -> AsyncStream<[ChatMessage]> {
        base.messages(chatId: chatId)
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        try await base.fetchAllChatsWithSource()
    }

    func finishLiveCall(_ chat: Chat, recording: VoiceCallRecording?) async throws {
        try await base.finishLiveCall(chat, recording: recording)
    }

    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws {
        try base.stageVoiceTurn(message, chatId: chatId)
    }

    func fetchChat(id: String) async throws -> Chat? {
        try await base.fetchChat(id: id)
    }

    func prepareHostedChat(chatId: String) async throws {
        try await base.prepareHostedChat(chatId: chatId)
    }

    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage] {
        try await base.conversationHistory(chatId: chatId, interviewId: interviewId)
    }

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        try await base.fetchMessages(chatId: chatId)
    }

    // MARK: - Writes

    func createCompanionChat(kind: ChatKind, name: String, personaId: String, sharing: Bool, save: Bool, journalId: String?, journalTitle: String?) async throws -> Chat {
        try await base.createCompanionChat(kind: kind, name: name, personaId: personaId, sharing: sharing, save: save, journalId: journalId, journalTitle: journalTitle)
    }

    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat {
        try await base.createChat(kind: kind, title: title, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId)
    }

    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        try await base.createInterviewChat(title: title, interviewId: interviewId, section: section, item: item)
    }

    func appendMessage(_ message: ChatMessage, to chatId: String) async throws {
        try await base.appendMessage(message, to: chatId)
        scheduleIndex(chatId: chatId)
    }

    func updateChatTitle(id: String, title: String) async throws {
        try await base.updateChatTitle(id: id, title: title)
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        try await base.updateInterviewProgress(chatId: chatId, item: item, sectionDone: sectionDone)
    }

    func reserveRecordingKey(chatId: String, key: String) async throws {
        try await base.reserveRecordingKey(chatId: chatId, key: key)
    }

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        try await base.updateRecording(chatId: chatId, recordingPath: recordingPath, durationSeconds: durationSeconds)
    }

    func deleteChat(id: String) async throws {
        try await base.deleteChat(id: id)
        remove(chatId: id)
    }

    // MARK: - Indexing hooks

    private func scheduleIndex(chatId: String) {
        guard !chatId.hasPrefix("companion-") else { return }
        guard DevFlags.aiModel1 else { return }
        let coordinator = self.coordinator
        let vectorId = Self.vectorId(for: chatId)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let messages = (try? await self.base.fetchMessages(chatId: chatId)) ?? []
            let hasUserTurn = messages.contains {
                $0.role == .user && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            guard hasUserTurn else { return }
            let formatted = Self.formatForIndexing(messages)
            guard !formatted.isEmpty else { return }
            let createdAt = messages.first?.createdAt ?? Date()
            do {
                try await coordinator.indexEntry(id: vectorId, text: formatted, createdAt: createdAt)
            } catch {
                chatIndexLog.error("indexChat failed (\(chatId, privacy: .private)): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func remove(chatId: String) {
        guard DevFlags.aiModel1 else { return }
        let coordinator = self.coordinator
        let vectorId = Self.vectorId(for: chatId)
        Task.detached(priority: .utility) {
            do {
                try await coordinator.removeEntry(id: vectorId)
            } catch {
                chatIndexLog.error("removeChat failed (\(chatId, privacy: .private)): \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
