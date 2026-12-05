import Foundation

enum LocalConversationError: LocalizedError {
    case unavailable, hostedUnavailable, interviewUnavailable, mirrorUnavailable, writeNotAccepted

    var errorDescription: String? {
        switch self {
        case .unavailable: "This conversation is unavailable on this device."
        case .hostedUnavailable: "This conversation cannot use hosted AI."
        case .interviewUnavailable: "Life Story Interviews require hosted AI. In AI settings, select Provider and use it for new conversations to start an interview."
        case .mirrorUnavailable: "This Mirror reflection is unavailable on this device. Open the reflection while connected and try again."
        case .writeNotAccepted: "The encrypted change could not be saved on this device. Try again."
        }
    }
}

/// Cache-only access. Repositories without local capabilities must fail closed.
@MainActor
protocol LocalJournalReading: AnyObject {
    func cachedEntries(accountID: String, focalID: String?) async throws -> [JournalEntry]
}

extension LocalJournalReading {
    func cachedEntries(accountID: String, focalID: String?) async throws -> [JournalEntry] {
        throw LocalConversationError.unavailable
    }
}

@MainActor
protocol LocalChatStoring: AnyObject {
    func cachedSessionExcerpts(for chat: Chat, matching query: String) async throws -> [String]
    func cachedChat(id: String) async throws -> Chat
    func cachedMessages(for chat: Chat) async throws -> [ChatMessage]
    func createLocalChat(_ chat: Chat) async throws
    func appendLocalMessage(_ message: ChatMessage, to chat: Chat) async throws
    func updateLocalTitle(_ title: String, for chat: Chat) async throws
}

extension LocalChatStoring {
    func cachedSessionExcerpts(for chat: Chat, matching query: String) async throws -> [String] { [] }
    func cachedSessionExcerpts(for chat: Chat) async throws -> [String] {
        try await cachedSessionExcerpts(for: chat, matching: "")
    }

    func requireHostedChat(id: String) async throws {
        guard try await cachedChat(id: id).localModelID == nil else {
            throw LocalConversationError.hostedUnavailable
        }
    }

    func cachedChat(id: String) async throws -> Chat { throw LocalConversationError.unavailable }
    func cachedMessages(for chat: Chat) async throws -> [ChatMessage] { throw LocalConversationError.unavailable }
    func createLocalChat(_ chat: Chat) async throws { throw LocalConversationError.unavailable }
    func appendLocalMessage(_ message: ChatMessage, to chat: Chat) async throws { throw LocalConversationError.unavailable }
    func updateLocalTitle(_ title: String, for chat: Chat) async throws { throw LocalConversationError.unavailable }

    func requireLocalChat(_ chat: Chat) async throws -> Chat {
        let stored = try await cachedChat(id: chat.id)
        guard chat.localModelID != nil, stored.userId == chat.userId, stored.localModelID == chat.localModelID,
              stored.kind == chat.kind, stored.interviewId == nil else { throw LocalConversationError.unavailable }
        return stored
    }
}
