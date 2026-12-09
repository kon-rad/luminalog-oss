import Foundation
import OSLog

/// Drives one conversation (design §7): live message history, optimistic
/// sends, streaming AI replies, dictation into the input field, and a
/// read-only mode for voice-call transcripts.
///
/// Persistence note: the view model persists BOTH sides of the exchange via
/// `ChatRepository.appendMessage` — `MockAIService` does not write back to
/// the repository. The production proxy ALSO persists server-side (spec
/// §5.4); this client-side write is for demo mode and instant UI
/// consistency, mirroring the JournalDetail pattern.
@MainActor
final class ChatViewModel: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "chat")

    /// A user message whose send did not complete; surfaced with a Retry
    /// affordance (design §7).
    struct FailedSend: Equatable {
        let message: ChatMessage
        /// True when the user message reached the repository and only the
        /// AI stream failed — retry then skips re-appending it.
        let isPersisted: Bool
        var explanation: String? = nil
    }

    enum DictationState: Equatable {
        case idle
        case listening
    }

    // MARK: - Published state

    @Published var draft = ""
    @Published private(set) var messages: [ChatMessage] = [] {
        didSet { reconcilePendingMessage() }
    }
    /// The just-sent user message, shown optimistically while the proxy
    /// persists it server-side (production path). Cleared the instant that
    /// server-written copy lands in `messages`, so it never renders twice. Nil
    /// in demo mode, where the view model persists the message itself.
    @Published private(set) var pendingUserMessage: ChatMessage?
    /// `messages.count` captured when `pendingUserMessage` was set; the pending
    /// bubble clears once the live stream grows past it (i.e. the server's copy
    /// arrived). Counting, not text-matching, so a repeated message still works.
    private var pendingBaselineCount = 0
    /// True once the first repository emission has landed.
    @Published private(set) var hasLoaded = false
    /// Accumulated partial assistant reply while streaming; nil otherwise.
    @Published private(set) var streamingReply: String?
    /// True between sending and the first streamed token (typing dots).
    @Published private(set) var isAwaitingFirstToken = false
    @Published private(set) var failedSend: FailedSend?
    /// Nav-bar title; updated locally after the first-message rename.
    @Published private(set) var title: String
    @Published private(set) var dictationState: DictationState = .idle
    @Published private(set) var dictationErrorMessage = ""
    @Published var showDictationDeniedAlert = false

    // MARK: - Dependencies & identity

    let chatId: String
    /// Voice-call transcripts open read-only: input hidden, banner shown.
    let isReadOnly: Bool

    @Published private(set) var chat: Chat?
    @Published private(set) var metadataError: String?
    private var localConversations: LocalConversationService?
    private var checkAccount: (@MainActor () throws -> Void)?
    @Published private(set) var openingFailed = false
    @Published private(set) var isOpening = false
    private var openingTask: Task<Void, Never>?
    private var localSend: Task<Void, Never>?
    private let repository: ChatRepository
    private let ai: AIService
    private let speech: SpeechTranscriber
    /// Set when this screen was opened to start a persona conversation; carries the opening line.
    /// An existing persona chat reopened from the list needs none: its stored `chat.persona` is enough.
    private let personaContext: PersonaContext?

    private var liveTask: Task<Void, Never>?
    private var hasStarted = false
    /// Set once the chat has been auto-titled so a slow `messages` stream
    /// can't cause a second rename.
    private var hasUpdatedTitle = false
    /// Set once the user sends at least one message in this session so leaving
    /// or backgrounding triggers immediate memory extraction.
    private var sentUserMessageInSession = false

    /// The in-flight dictation stream consumer; cancelled in deinit.
    private var dictationTask: Task<Void, Never>?
    /// Identifies the current dictation session so a finishing old session
    /// can never clobber the state/text of a newer one.
    private var dictationSessionId = UUID()

    init(
        chatId: String,
        kind: ChatKind,
        title: String,
        chats: ChatRepository,
        ai: AIService,
        speech: SpeechTranscriber,
        persona: PersonaContext? = nil
    ) {
        self.personaContext = persona
        self.chatId = chatId
        self.isReadOnly = kind == .voice
        self.title = title
        self.repository = chats
        self.ai = ai
        self.speech = speech
    }

    deinit {
        liveTask?.cancel()
        dictationTask?.cancel()
        openingTask?.cancel()
        localSend?.cancel()
    }

    // MARK: - Derived state

    /// Who the assistant is in this chat, from the stored chat or, before it loads, the start request.
    var persona: ChatPersona? {
        chat?.persona ?? personaContext.map(ChatPersona.init)
    }

    var isResponding: Bool {
        isAwaitingFirstToken || streamingReply != nil
    }

    var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hasLoaded && chat != nil
            && !isResponding
            && failedSend == nil
    }

    // MARK: - Lifecycle

    /// Awaits the first message snapshot, then mirrors live updates.
    /// Idempotent — the view stays mounted across navigation.
    func start(localConversations: LocalConversationService? = nil, generateOpening: Bool = false) async {
        guard !hasStarted else { return }
        hasStarted = true
        self.localConversations = localConversations
        await resolveChat()

        for await first in repository.messages(chatId: chatId) {
            messages = first
            break
        }
        hasLoaded = true

        liveTask = Task { [weak self] in
            guard let stream = self?.repository.messages(chatId: self?.chatId ?? "") else { return }
            for await messages in stream {
                guard let self, !Task.isCancelled else { return }
                self.messages = messages
            }
        }
        if generateOpening { await openConversation() }
    }

    /// Only called for a chat this screen just created, or an explicit retry.
    /// A history link may first observe an empty offline snapshot of an older chat.
    func openConversation() async {
        guard let chat, !isReadOnly, hasLoaded, messages.isEmpty, !isResponding,
              !sentUserMessageInSession, !Task.isCancelled else { return }
        openingFailed = false
        if chat.persona != nil, let line = personaContext?.persona.openingLine,
           !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A persona greets with its own authored line: no model call.
            let opener = ChatMessage(id: "opening", role: .assistant, text: line, createdAt: chat.createdAt)
            do { try await repository.appendMessage(opener, to: chat.id) }
            catch { openingFailed = messages.isEmpty }
            return
        }
        isOpening = true
        isAwaitingFirstToken = true
        let task = Task { @MainActor in
            do {
                try checkAccount?()
                var details: PromptDetails?
                let capture: @MainActor @Sendable (PromptDetails) -> Void = { details = $0 }
                let stream: AsyncThrowingStream<String, Error>
                var localSession: LocalConversationSession?
                if chat.localModelID != nil {
                    guard let localConversations else { throw LocalConversationError.unavailable }
                    let session = try await localConversations.prepare(chat: chat, workload: .text)
                    localSession = session
                    stream = try await localConversations.reply(in: session, message: nil, onPromptDetails: capture)
                } else {
                    stream = ai.streamChatOpening(chatId: chat.id, onPromptDetails: capture)
                }
                var reply = ""
                for try await delta in stream {
                    try Task.checkCancellation()
                    try checkAccount?()
                    guard messages.isEmpty else { return }
                    reply += delta
                }
                try Task.checkCancellation()
                try checkAccount?()
                guard messages.isEmpty else { return }
                let question = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !question.isEmpty else { throw AIServiceError.unavailable }
                let opener = ChatMessage(id: "opening", role: .assistant, text: question,
                                         createdAt: chat.createdAt, promptDetails: details)
                if let localSession, let localConversations {
                    try await localConversations.append(opener, in: localSession)
                } else {
                    try await repository.appendMessage(opener, to: chat.id)
                }
            } catch {
                if !Task.isCancelled && (error as? LocalModelError) != .signedOut && messages.isEmpty {
                    openingFailed = true
                }
            }
        }
        openingTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        openingTask = nil
        isOpening = false
        isAwaitingFirstToken = false
    }

    func skipOpening() { openingTask?.cancel() }
    func resolveChat() async {
        do {
            let record = try await repository.cachedChat(id: chatId)
            guard record.id == chatId, (record.kind == .voice) == isReadOnly else {
                throw LocalConversationError.unavailable
            }
            checkAccount = try localConversations?.accountGuard(for: record.userId)
            chat = record
            metadataError = nil
        } catch {
            chat = nil
            metadataError = "The conversation could not be opened. Unlock your journal and try again."
        }
    }

    func cancelLocalReply() { localSend?.cancel() }

    // MARK: - Sending

    func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasLoaded, chat != nil, !text.isEmpty, !isResponding, failedSend == nil, !isReadOnly else { return }
        openingFailed = false
        sentUserMessageInSession = true
        // Fires on send, not on response: this measures the user's action, and a
        // failed request is still an attempt to use the feature. Carries no
        // properties at all, because the only thing to say about a chat message
        // is its content.
        Analytics.capture(.chatMessageSent)
        stopDictation()
        draft = ""
        await deliver(ChatMessage(role: .user, text: text), alreadyPersisted: false)
    }

    /// Re-attempts the failed send: re-appends the user message only when it
    /// never reached the repository, then re-runs the AI stream.
    func retry() async {
        guard let failed = failedSend, !isResponding else { return }
        failedSend = nil
        await deliver(failed.message, alreadyPersisted: failed.isPersisted)
    }

    func discardFailedSend() {
        failedSend = nil
    }

    /// Triggers immediate memory extraction when the user leaves or backgrounds a
    /// text chat session in which they sent new messages.
    func extractIfNeeded(reconciler: UserFactReconciler?, personaMemories: PersonaMemoryService? = nil) {
        guard !isReadOnly, sentUserMessageInSession, let chat else { return }
        if chat.persona != nil {
            guard let personaMemories else { return }
            do { try checkAccount?() } catch { return }
            sentUserMessageInSession = false
            let transcript = messages
            Task { try? await personaMemories.extract(chat: chat, messages: transcript) }
            return
        }
        guard let reconciler else { return }
        do { try checkAccount?() } catch { return }
        guard let episode = UserFactPlanner.episode(from: chat, messages: messages, requireSettled: false) else { return }
        sentUserMessageInSession = false
        Task { [checkAccount] in
            do { try checkAccount?() } catch { return }
            await reconciler.extractNow(episode: episode)
        }
    }

    private func deliver(_ message: ChatMessage, alreadyPersisted: Bool) async {
        guard let chat else { return }
        isAwaitingFirstToken = true
        defer {
            isAwaitingFirstToken = false
            streamingReply = nil
        }
        do { try checkAccount?() }
        catch { return }
        if chat.localModelID != nil {
            let task = Task { await deliverLocal(message, chat: chat, alreadyPersisted: alreadyPersisted) }
            localSend = task
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            localSend = nil
            return
        }
        // When the proxy persists both sides server-side (spec §5.4), the
        // client must not write them too or every message would be stored —
        // and shown — twice. It instead shows the user message optimistically
        // until the server's copy streams back.
        let serverPersists = ai.persistsChatReplies
        var persisted = alreadyPersisted

        if !persisted {
            let isFirstUserMessage = !messages.contains { $0.role == .user }
            if serverPersists {
                pendingUserMessage = message
                pendingBaselineCount = messages.count
            } else {
                do {
                    try await repository.appendMessage(message, to: chatId)
                } catch {
                    Self.logger.error("append user message failed: \(error.localizedDescription, privacy: .public)")
                    failedSend = FailedSend(message: message, isPersisted: false)
                    return
                }
            }
            persisted = true
            if isFirstUserMessage {
                await updateTitle(from: message.text)
            }
        }

        isAwaitingFirstToken = true
        var reply = ""
        do {
            var details: PromptDetails?
            let stream = ai.streamChatReply(chatId: chatId, message: message.text, messageId: message.id) { details = $0 }
            for try await delta in stream {
                try checkAccount?()
                isAwaitingFirstToken = false
                reply += delta
                streamingReply = reply
            }
            isAwaitingFirstToken = false
            streamingReply = nil
            // Demo mode persists the reply itself; the proxy already has.
            try checkAccount?()
            if !reply.isEmpty && !serverPersists {
                try await repository.appendMessage(
                    ChatMessage(role: .assistant, text: reply, promptDetails: details),
                    to: chatId
                )
            }
        } catch {
            Self.logger.error("chat stream failed: \(error.localizedDescription, privacy: .public)")
            isAwaitingFirstToken = false
            streamingReply = nil
            // Drop the optimistic bubble; the Retry row owns the recovery UI.
            pendingUserMessage = nil
            var explanation: String?
            if case ProxyAPIError.httpError(413, _) = error {
                explanation = "This conversation exceeds the model’s limit. Your message is saved. Start a new chat to continue."
            } else if error is ConversationHistoryError {
                explanation = error.localizedDescription
            }
            failedSend = FailedSend(message: message, isPersisted: persisted, explanation: explanation)
        }
    }

    private func deliverLocal(_ message: ChatMessage, chat: Chat, alreadyPersisted: Bool) async {
        var persisted = alreadyPersisted
        do {
            guard let localConversations else { throw LocalConversationError.unavailable }
            let session = try await localConversations.prepare(chat: chat, workload: .text)
            if !persisted {
                let shouldTitle = !hasUpdatedTitle && !messages.contains { $0.role == .user }
                try await localConversations.append(message, in: session)
                persisted = true
                if shouldTitle {
                    let newTitle = Self.title(from: message.text)
                    if (try? await localConversations.updateTitle(newTitle, in: session)) != nil {
                        try localConversations.validate(session)
                        hasUpdatedTitle = true
                        title = newTitle
                    }
                }
            }
            var reply = ""
            var details: PromptDetails?
            let stream = try await localConversations.reply(in: session, message: message) { details = $0 }
            for try await delta in stream {
                try localConversations.validate(session)
                isAwaitingFirstToken = false
                reply += delta
                streamingReply = reply
            }
            try localConversations.validate(session)
            guard !reply.isEmpty else { throw LocalModelError.generationFailed }
            // The assistant ID, like the user's, survives a retry after an
            // ambiguous local enqueue (for example, interruption during cache verification).
            let assistant = ChatMessage(id: message.localReplyID, role: .assistant, text: reply, promptDetails: details)
            try await localConversations.append(assistant, in: session)
        } catch {
            if (error as? LocalModelError) == .signedOut { return }
            let reason = Task.isCancelled ? "Reply stopped." : error.localizedDescription
            failedSend = FailedSend(message: message, isPersisted: persisted, explanation: reason)
        }
    }

    /// Clears the optimistic user bubble once the server-persisted copy of the
    /// just-sent message has arrived in the live stream (`messages` grew past
    /// the baseline). Safe because only one send is ever in flight (`canSend`).
    private func reconcilePendingMessage() {
        guard pendingUserMessage != nil, messages.count > pendingBaselineCount else { return }
        pendingUserMessage = nil
    }

    // MARK: - Title

    /// New chats are titled from their first user message (~40 chars).
    /// Best-effort: a failed rename never blocks the conversation.
    private func updateTitle(from text: String) async {
        guard !hasUpdatedTitle else { return }
        hasUpdatedTitle = true
        // A persona chat keeps the persona's name as its title.
        guard chat?.persona == nil else { return }
        let newTitle = Self.title(from: text)
        do {
            try await repository.updateChatTitle(id: chatId, title: newTitle)
            title = newTitle
        } catch {
            Self.logger.error("rename chat failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func title(from text: String) -> String {
        let firstLine = text
            .components(separatedBy: .newlines)
            .first?
            .trimmingCharacters(in: .whitespaces) ?? text
        guard firstLine.count > 40 else { return firstLine }
        return String(firstLine.prefix(40)).trimmingCharacters(in: .whitespaces) + "…"
    }

    // MARK: - Dictation (same pattern as CreateEntryViewModel, simplified)

    /// Starts a dictation session into the input field. Partial transcripts
    /// are *cumulative*, so each partial replaces the current session
    /// segment: we snapshot the draft at session start (`base`) and set
    /// `draft = base + partial`.
    func startDictation() async {
        guard let chat, dictationState == .idle, !isReadOnly else { return }
        let sessionId = UUID()
        dictationSessionId = sessionId
        let authorized = await speech.requestAuthorization()
        guard dictationSessionId == sessionId else { return }
        do { try checkAccount?() } catch { return }
        guard authorized else {
            dictationErrorMessage = SpeechTranscriberError.notAuthorized.localizedDescription
            showDictationDeniedAlert = true
            return
        }

        let base = dictationBase(from: draft)
        dictationState = .listening
        let stream = chat.localModelID == nil ? speech.startLiveTranscription() : speech.startOnDeviceLiveTranscription()

        dictationTask = Task { [weak self] in
            do {
                for try await partial in stream {
                    guard let self,
                          self.dictationSessionId == sessionId,
                          self.dictationState == .listening
                    else { return }
                    self.draft = base + partial
                }
            } catch let error as SpeechTranscriberError {
                guard let self, dictationSessionId == sessionId else { return }
                dictationErrorMessage = error.localizedDescription
                showDictationDeniedAlert = true
            } catch {
                Self.logger.error("dictation stream failed: \(error.localizedDescription, privacy: .public)")
            }
            if let self, self.dictationSessionId == sessionId {
                self.dictationState = .idle
            }
        }
    }

    func stopDictation() {
        dictationSessionId = UUID()
        guard dictationState == .listening else { return }
        speech.stopLiveTranscription()
        dictationState = .idle
    }

    func toggleDictation() async {
        if dictationState == .listening {
            stopDictation()
        } else {
            await startDictation()
        }
    }

    /// Mic-button action for the chat input (design §7): tap to start
    /// dictating, tap again to stop and send the transcript straight away.
    /// The live transcript has been filling `draft` as the user speaks, so
    /// stopping simply hands it to `send()` (which no-ops on empty input).
    func toggleDictationAndSend() async {
        if dictationState == .listening {
            stopDictation()
            await send()
        } else {
            await startDictation()
        }
    }

    private func dictationBase(from current: String) -> String {
        guard !current.isEmpty else { return "" }
        if let last = current.last, last.isWhitespace { return current }
        return current + " "
    }
}

// MARK: - Preview hooks

#if DEBUG
extension ChatViewModel {
    /// Seeds transient state so previews can render streaming/failed UI.
    func setPreviewState(
        streamingReply: String? = nil,
        isAwaitingFirstToken: Bool = false,
        failedSend: FailedSend? = nil
    ) {
        self.streamingReply = streamingReply
        self.isAwaitingFirstToken = isAwaitingFirstToken
        self.failedSend = failedSend
    }
}
#endif
