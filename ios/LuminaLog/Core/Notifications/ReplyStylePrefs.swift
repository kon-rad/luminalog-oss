import Foundation

/// How the AI words its replies in chats and calls. Stored on this phone and sent with each
/// request; the API turns it into a line in the system prompt.
enum ReplyStylePrefs {
    static let shortRepliesKey = "ll-reply.short"
    static let defaultShortReplies = false

    /// Read when a request is built, so a change applies to the next message or call turn.
    static var shortReplies: Bool {
        UserDefaults.standard.object(forKey: shortRepliesKey) as? Bool ?? defaultShortReplies
    }
}
