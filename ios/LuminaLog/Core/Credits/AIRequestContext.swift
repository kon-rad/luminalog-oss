import Foundation

/// Who started a hosted AI call. The server keeps part of the monthly allowance
/// for calls the person asked for, so automatic work is tagged.
enum AIRequestOrigin: String, Equatable, Sendable {
    /// The person tapped something. Sent as no header at all.
    case user
    /// The app started the call by itself (memory, summaries, maps, daily
    /// content, indexing). Sent as `X-Argo-AI-Origin: background`.
    case background
}

/// Task-local description of the AI call in progress. `ProxyAPIClient` reads it
/// when it builds a request, so a caller tags a whole unit of work once:
///
///     try await AIRequestContext.$origin.withValue(.background) {
///         try await ai.generateEntryAI(journalId: id)
///     }
///
/// Task-locals are inherited by child tasks and by `Task { }`, not by
/// `Task.detached`.
enum AIRequestContext {

    /// Absent means the person asked for it.
    @TaskLocal static var origin: AIRequestOrigin = .user

    /// One id per action of the person, bound by a caller that retries the same
    /// action. When nil the client makes one id per call and reuses it across
    /// its own token, consent and transient retries.
    @TaskLocal static var operationId: String?

    /// False for a call with its own quiet fallback (the hosted voice used while
    /// the on-device one loads): a refusal is thrown but no screen is raised.
    @TaskLocal static var presentsRefusal: Bool = true
}

/// The person's switch for automatic AI processing (Menu > AI credits).
///
/// When it is off the client refuses automatic generation calls before they
/// reach the network, so they use no credits. Search indexing of new entries
/// is not paused: there is no catch-up for a missed index write.
enum AutomaticProcessingPolicy {

    static let enabledKey = "ll-allowance-automatic-processing"
    static let defaultEnabled = true

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) == nil ? defaultEnabled : defaults.bool(forKey: enabledKey)
    }
}
