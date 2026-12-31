import Foundation

/// Splits a streamed LLM reply into speakable sentences so text-to-speech can
/// start on the first sentence while the rest is still arriving.
struct VoiceSentenceChunker {

    /// Sentences shorter than this are held and joined with the next one, so
    /// "Hi." or "1." is not synthesized as its own clip.
    private let minimumLength: Int
    private var buffer = ""
    private var openingPhrase: Bool

    private let personalVoice: Bool

    init(minimumLength: Int = 12, openingPhrase: Bool = false, personalVoice: Bool = false) {
        self.personalVoice = personalVoice
        self.openingPhrase = openingPhrase || personalVoice
        self.minimumLength = minimumLength
    }

    /// Feed one streamed delta; returns every sentence it completed.
    mutating func feed(_ delta: String) -> [String] {
        buffer += delta
        var out: [String] = []
        while let end = nextBoundary() {
            openingPhrase = false
            let sentence = buffer[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = String(buffer[end...])
            if !sentence.isEmpty { out.append(sentence) }
        }
        return out
    }

    private func nextBoundary() -> String.Index? {
        let sentence = Self.sentenceEnd(in: buffer, minimumLength: minimumLength, opening: openingPhrase)
        guard personalVoice, openingPhrase else { return sentence }

        // Pocket renders a whole clip before playback. Keep natural pauses,
        // but start a long opening early, leaving at least two words to follow.
        let words = buffer.split(maxSplits: 8, whereSeparator: \.isWhitespace)
        guard words.count >= 8 else { return sentence }
        // Keep a seventh word with its sentence when it closes the clause.
        if let sentence, sentence <= words[7].startIndex { return sentence }
        return words[5].endIndex
    }

    /// The trailing text once the stream is over (may lack end punctuation).
    mutating func flush() -> String? {
        let rest = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = ""
        return rest.isEmpty ? nil : rest
    }

    /// Index just past the first sentence terminator that is followed by
    /// whitespace. Requiring the following whitespace keeps "3.5" and "e.g."
    /// mid-token from splitting, and means the final sentence waits for `flush`.
    private static func sentenceEnd(in text: String, minimumLength: Int, opening: Bool) -> String.Index? {
        var index = text.startIndex
        var count = 0
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            count += 1
            if character == "\n" && count > minimumLength {
                return next
            }
            // Release a greeting or complete opening clause while the model
            // generates the question. Never split inside a number or a word.
            // A final question often arrives before metadata and the SSE
            // terminator. It can be spoken without waiting for another token.
            if opening, count >= 7, next == text.endIndex, "?!".contains(character) {
                return next
            }
            if opening, count >= 12, ",;:".contains(character),
               next < text.endIndex, text[next].isWhitespace {
                return next
            }
            if ".!?".contains(character), next < text.endIndex, count >= (opening ? 7 : minimumLength) {
                // Swallow closing quotes or brackets that belong to the sentence.
                var end = next
                while end < text.endIndex, "\"')]”’".contains(text[end]) {
                    end = text.index(after: end)
                }
                if end < text.endIndex, text[end].isWhitespace {
                    return end
                }
            }
            index = next
        }
        return nil
    }
}

/// Text rules shared by the local voice call.
enum VoiceTurnText {

    /// Spoken when the reply cannot be fetched. The call stays up and stays local:
    /// there is no fallback to another provider or to a cloud voice service.
    static let unreachableLine = "I can't reach the model right now. Give me a moment and try again."

    /// Cleans LLM output for on-device TTS: strips markdown markers, replaces
    /// dashes with natural pauses, collapses whitespace, and returns "" when no
    /// speakable characters remain (so punctuation-only fragments never crash TTS).
    static func sanitizeForSpeech(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "```", with: " ")
        s = s.replacingOccurrences(of: "**", with: "")
        s = s.replacingOccurrences(of: "__", with: "")
        s = s.replacingOccurrences(of: "`", with: "")
        s = s.replacingOccurrences(of: "*", with: "")
        s = s.replacingOccurrences(of: "#", with: "")
        s = s.replacingOccurrences(of: "\u{2014}", with: ", ")
        s = s.replacingOccurrences(of: "\u{2013}", with: ", ")
        let collapsed = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        return collapsed
    }


}

/// Body of `POST /v1/ai/voice-turn`. Everything is plaintext built on device;
/// there is deliberately no audio and no key field.
struct VoiceTurnRequest: Encodable, Equatable {
    let includePromptDetails = true
    let useConversationModel = true

    struct Turn: Encodable, Equatable {
        let role: String
        let content: String
    }

    let chatId: String
    let message: String
    let history: [Turn]
    var personaId: String?
    var shareMemories: Bool?
    var shareJournal: Bool?
    var shareBiography: Bool?
    var isOpening: Bool?
    var name: String?
    var bio: String?
    var profile: [String: String]?
    var todayContext: String?
    var webQuery: String?
    var ragContext: String?
    var aboutMe: [String]? = nil
    var memoryContext: String?
    var recentThreads: String?
    var focalEntry: String?
    var now: String?
    /// Present when the turn belongs to a Life Story Interview sitting.
    var interview: Interview?
    struct Interview: Encodable, Equatable {
        let section: String
        let item: String
        let resumed: Bool
    }

    // Older servers silently truncate requests over forty prior messages.
    // Use the versioned route for those turns so a partial conversation is never sent to inference.
    var endpoint: String { history.count > 40 ? "/v1/ai/voice-turn/full" : "/v1/ai/voice-turn" }

    init(
        chatId: String,
        message: String,
        history: [ChatMessage],
        context: VoiceCallContext?,
        now: String,
        isOpening: Bool = false,
        interview: Interview? = nil
    ) {
        self.chatId = chatId
        self.message = message
        self.history = history.map {
            Turn(role: $0.role == .assistant ? "assistant" : "user", content: $0.text)
        }
        self.isOpening = isOpening ? true : nil
        if let id = context?.personaId {
            personaId = id
            let share = context?.companionSharing == true
            let isClone = id == JournalCompanion.aiCloneId
            shareJournal = share
            shareBiography = isClone ? true : share
            shareMemories = isClone ? true : share
            self.now = now
            if !share && !isClone { return }
            if isClone && !share {
                self.name = context?.name
                self.bio = context?.bio
                self.profile = context?.profile
                self.memoryContext = context?.memoryContext
                return
            }
        }
        self.name = context?.name
        self.now = now
        self.interview = interview
        // An interview is the user's own telling: the interviewer gets their name
        // and nothing from the journal.
        guard interview == nil else { return }
        self.bio = context?.bio
        self.profile = context?.profile
        self.todayContext = context?.todayContext
        if context?.personaId == nil { self.aboutMe = context?.aboutMe }
        self.memoryContext = context?.memoryContext
        self.recentThreads = context?.recentThreads
        self.focalEntry = context?.focalEntry
        self.webQuery = context?.webQuery
        self.ragContext = context?.ragContext
    }
}
