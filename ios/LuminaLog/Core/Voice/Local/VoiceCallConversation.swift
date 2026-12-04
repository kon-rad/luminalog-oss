import Foundation

/// One immutable conversation route for the entire call, including its opening.
@MainActor
struct VoiceCallConversation {
    let chat: Chat
    let checkAccount: @MainActor () throws -> Void
    private let local: (LocalConversationService, LocalConversationSession)?

    init(chat: Chat, broker: LocalConversationService?) async throws {
        self.chat = chat
        checkAccount = try broker?.accountGuard(for: chat.userId) ?? { try Task.checkCancellation() }
        if chat.localModelID != nil {
            guard let broker else { throw LocalConversationError.unavailable }
            local = (broker, try await broker.prepare(chat: chat, workload: .voice))
        } else {
            local = nil
        }
        try checkAccount()
    }

    func initialContext(hosted: () async throws -> VoiceCallContext?) async throws -> VoiceCallContext? {
        try checkAccount()
        guard local == nil else { return nil }
        let context = try? await hosted()
        try checkAccount()
        return context
    }

    func turnContext(hosted: () async -> String) async throws -> String {
        try checkAccount()
        guard local == nil else { return "" }
        let context = await hosted()
        try checkAccount()
        return context
    }

    func consume(message: ChatMessage?, history: [ChatMessage],
                 hosted: () -> AsyncThrowingStream<String, Error>,
                 receive: (VoiceReplyChunk) -> Void) async throws {
        try checkAccount()
        if let (broker, session) = local {
            var details: PromptDetails?
            let stream = try await broker.reply(in: session, message: message, voiceHistory: history) { details = $0 }
            for try await delta in stream {
                try checkAccount()
                receive(VoiceReplyChunk(delta: delta, interview: nil, promptDetails: details))
                details = nil
            }
        } else {
            for try await payload in hosted() {
                try checkAccount()
                if let chunk = try? JSONDecoder().decode(VoiceReplyChunk.self, from: Data(payload.utf8)) {
                    receive(chunk)
                }
            }
        }
        try checkAccount()
    }

    func append(_ message: ChatMessage, using chats: ChatRepository) async throws {
        try checkAccount()
        if let (broker, session) = local {
            try await broker.append(message, in: session)
        } else {
            try await chats.appendMessage(message, to: chat.id)
        }
        try checkAccount()
    }
}

struct VoiceReplyChunk: Decodable {
    let delta: String?
    let interview: InterviewProgress?
    var promptDetails: PromptDetails? = nil

    struct InterviewProgress: Decodable {
        let item: String?
        let sectionComplete: Bool
    }
}
