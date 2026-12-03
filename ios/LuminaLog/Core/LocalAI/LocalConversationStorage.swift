import Foundation
import Observation

enum LocalConversationError: LocalizedError {
    case unavailable, hostedUnavailable, interviewUnavailable, mirrorUnavailable, writeNotAccepted

    var errorDescription: String? {
        switch self {
        case .unavailable: "This conversation is unavailable on this device."
        case .hostedUnavailable: "This conversation cannot use hosted AI."
        case .interviewUnavailable: "Life Story Interviews require hosted AI. Choose Hosted in Local Models to start an interview."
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
    func cachedChat(id: String) async throws -> Chat
    func cachedMessages(for chat: Chat) async throws -> [ChatMessage]
    func createLocalChat(_ chat: Chat) async throws
    func appendLocalMessage(_ message: ChatMessage, to chat: Chat) async throws
    func updateLocalTitle(_ title: String, for chat: Chat) async throws
}

extension LocalChatStoring {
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

@MainActor @Observable
final class LocalChatSyncStatus {
    private struct Key: Hashable {
        let owner: String
        let chat: String
    }
    private var failures: [Key: Set<String>] = [:]

    func recordCompletion(accountID: String, chatID: String, documentPath: String, rejected: Bool) {
        let key = Key(owner: accountID, chat: chatID)
        if rejected {
            failures[key, default: []].insert(documentPath)
        } else {
            failures[key]?.remove(documentPath)
            if failures[key]?.isEmpty == true { failures.removeValue(forKey: key) }
        }
    }

    func issue(accountID: String, chatID: String) -> String? {
        failures[Key(owner: accountID, chat: chatID)] != nil
            ? "An encrypted change could not sync. Check this conversation and retry the missing change."
            : nil
    }
}
