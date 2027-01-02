import Foundation

/// One immutable conversation route for the entire call, including its opening.
@MainActor
struct VoiceCallConversation {
    let chat: Chat
    /// Predefined, non-editable voice for a persona call (nil for Argo, where the user chooses).
    let lockedVoice: CallVoiceChoice?
    let isPersonalClone: Bool
    let checkAccount: @MainActor () throws -> Void

    init(chat: Chat, lockedVoice: CallVoiceChoice? = nil, isPersonalClone: Bool = false) {
        self.isPersonalClone = isPersonalClone
        self.chat = chat
        self.lockedVoice = lockedVoice
        checkAccount = { try Task.checkCancellation() }
    }

    func hostedContext(_ hosted: () async throws -> VoiceCallContext?) async throws -> VoiceCallContext? {
        try checkAccount()
        let context = try await hosted()
        try checkAccount()
        return context
    }

    func consume(message: ChatMessage?, history: [ChatMessage],
                 hosted: () -> AsyncThrowingStream<String, Error>,
                 receive: (VoiceReplyChunk) -> Void) async throws {
        try checkAccount()
        for try await payload in hosted() {
            try checkAccount()
            if let chunk = try? JSONDecoder().decode(VoiceReplyChunk.self, from: Data(payload.utf8)) {
                receive(chunk)
            }
        }
        try checkAccount()
    }

}

struct VoiceReplyChunk: Decodable {
    let delta: String?
    var tool: String? = nil
    var active: Bool? = nil
    let interview: InterviewProgress?
    var promptDetails: PromptDetails? = nil

    struct InterviewProgress: Decodable {
        let item: String?
        let sectionComplete: Bool
    }
}
