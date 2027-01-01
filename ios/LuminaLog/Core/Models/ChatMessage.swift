import Foundation

/// Who authored a chat message.
enum MessageRole: String, Codable, Sendable {
    case user
    case assistant
}

/// A journal-entry citation attached to an assistant message (RAG source).
/// Voice calls populate the richer fields (title/type/date/score); text chats
/// may only set journalId + snippet, so the extra fields default to empty.
struct MessageSource: Codable, Equatable, Sendable {
    var journalId: String
    var snippet: String
    var title: String = ""
    var type: String = ""
    var date: String = ""
    var score: Double = 0
}

/// Known engine usage for one voice message. Stored as one encrypted field.
/// Nil/empty values mean unrecorded, not today's preference or an assumed engine.
struct ConversationModelUsage: Codable, Equatable, Sendable {
    var textModelID: String?
    var speechToTextModelID: String?
    var textToSpeechVoiceIDs: [String]

    init(textModelID: String? = nil, speechToTextModelID: String? = nil, textToSpeechVoiceIDs: [String] = []) {
        self.textModelID = textModelID
        self.speechToTextModelID = speechToTextModelID
        self.textToSpeechVoiceIDs = textToSpeechVoiceIDs
    }
}

/// The input captured at inference time for one reply. Context contains the
/// individual excerpts already incorporated in the system prompt.
struct PromptDetails: Codable, Equatable, Sendable {
    struct Message: Codable, Equatable, Sendable {
        let role: String
        let content: String
    }

    struct Section: Codable, Equatable, Sendable {
        let title: String
        let content: String
    }

    struct ToolCall: Codable, Equatable, Sendable {
        let name: String
        let query: String
        let result: String
    }

    var toolCalls: [ToolCall]? = nil
    let systemPrompt: String
    let messages: [Message]
    let context: [Section]
    var textModelID: String? = nil
    var requestedTextModelID: String? = nil
    var reportedTextModelID: String? = nil
}

/// One message — `chats/{chatId}/messages/{messageId}` in Firestore.
struct ChatMessage: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var role: MessageRole
    var text: String
    var createdAt: Date
    /// Order of finalized speech in this sitting, independent of wall-clock changes.
    var voiceSequence: Int?
    /// Added for new calls; older clients/records omit this encrypted metadata.
    var modelUsage: ConversationModelUsage?
    /// Journal entries the assistant drew on for this reply (proxy-written).
    var sources: [MessageSource]?
    var promptDetails: PromptDetails?
    var imageRef: String?
    var promptDetailsExceededStorageLimit: Bool?

    static func transcriptOrder(_ lhs: Self, _ rhs: Self) -> Bool {
        switch (lhs.voiceSequence, rhs.voiceSequence) {
        case let (left?, right?): return (left, lhs.id) < (right, rhs.id)
        case (nil, nil): return (lhs.createdAt, lhs.id) < (rhs.createdAt, rhs.id)
        case (nil, _): return true
        case (_, nil): return false
        }
    }

    /// A stable assistant document for retrying this local user turn.
    var localReplyID: String { id + "-reply" }

    init(
        id: String = UUID().uuidString,
        role: MessageRole,
        text: String,
        createdAt: Date = Date(),
        sources: [MessageSource]? = nil,
        voiceSequence: Int? = nil,
        modelUsage: ConversationModelUsage? = nil,
        promptDetails: PromptDetails? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.sources = sources
        self.voiceSequence = voiceSequence
        self.modelUsage = modelUsage ?? promptDetails?.textModelID.map { ConversationModelUsage(textModelID: $0) }
        self.promptDetails = promptDetails
    }
}
