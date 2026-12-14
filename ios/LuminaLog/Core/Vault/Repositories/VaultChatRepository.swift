import Foundation

/// `ChatRepository` on a vault account. A conversation is one record; its
/// messages are stored in batches of at most 50, and a new turn is staged as
/// "append these messages", so turns written on two devices merge by message ID.
@MainActor
final class VaultChatRepository: ChatRepository {

    let session: VaultSession

    init(session: VaultSession) {
        self.session = session
    }

    // MARK: - Reading

    private func decode(_ records: [VaultJSONObject]) async throws -> [Chat] {
        let key = try session.key()
        let uid = session.uid
        var seen = Set<String>()
        let journalIds = records.compactMap { $0["journalId"]?.stringValue }.filter { seen.insert($0).inserted }
        // The title of a linked entry is resolved in one batch; a failure there never hides the chat.
        let linked = (try? await session.records(ids: journalIds)) ?? [:]
        func journalTitle(_ record: VaultJSONObject) -> String? {
            guard let id = record["journalId"]?.stringValue, let entry = linked[id],
                  let field = VaultSealedField(json: entry["fields"]?[VaultRecordMapping.EntryField.title]) else { return nil }
            return try? key.open(field)
        }
        return records.compactMap { VaultRecordMapping.chat($0, uid: uid, key: key, journalTitle: journalTitle($0)) }
    }

    private func loadChats() async throws -> [Chat] {
        var records: [VaultJSONObject] = []
        var next: String?
        repeat {
            let page = try await session.timelinePage(.conversation, before: next)
            records += page.records
            next = page.next
        } while next != nil
        return try await decode(records).sorted { ($0.lastMessageAt, $0.id) > ($1.lastMessageAt, $1.id) }
    }

    private func loadChat(_ id: String) async throws -> Chat? {
        guard let record = try await session.record(id: id) else { return nil }
        return try await decode([record]).first
    }

    /// The messages of one conversation, oldest first. `strict` throws instead of leaving anything out.
    private func loadMessages(_ chatId: String, strict: Bool = false) async throws -> [ChatMessage] {
        guard let found = try await session.conversation(id: chatId) else {
            if strict { throw ConversationHistoryError.incomplete }
            return []
        }
        let key = try session.key()
        let decoded = found.messages.compactMap { VaultRecordMapping.chatMessage($0, key: key) }
        if strict && decoded.count != found.messages.count { throw ConversationHistoryError.incomplete }
        return decoded.sorted(by: ChatMessage.transcriptOrder)
    }

    func chats() -> AsyncStream<[Chat]> {
        session.live(isRelevant: { _ in true }) { [weak self] in
            try await self?.loadChats() ?? []
        }
    }

    func messages(chatId: String) -> AsyncStream<[ChatMessage]> {
        let prefix = chatId + "#"
        return session.live(isRelevant: { ids in ids.contains { $0 == chatId || $0.hasPrefix(prefix) } }) { [weak self] in
            try await self?.loadMessages(chatId) ?? []
        }
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        (try await loadChats(), true)
    }

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        try await loadMessages(chatId)
    }

    /// A verified history for hosted inference: every turn decrypts, or the call fails.
    func conversationHistory(chatId: String, interviewId: String?) async throws -> [ChatMessage] {
        guard let current = try await loadChat(chatId) else { throw ConversationHistoryError.incomplete }
        guard let interviewId else { return try await loadMessages(chatId, strict: true) }
        guard current.interviewId == interviewId else { throw ConversationHistoryError.incomplete }
        let sittings = try await loadChats().filter { $0.interviewId == interviewId }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        var history: [ChatMessage] = []
        for sitting in sittings { history += try await loadMessages(sitting.id, strict: true) }
        return history
    }

    // MARK: - Writing

    private func create(_ chat: Chat) async throws -> Chat {
        let draft = try VaultRecordMapping.conversationRecord(chat, key: try session.key())
        try await session.stage([.upsert(VaultUpsert(
            id: chat.id, itemType: VaultRecordType.conversation, baseRev: nil, result: draft.json, patch: nil,
            onDivergence: .overwrite))])
        return chat
    }

    private func requireConversation(_ id: String) async throws -> VaultJSONObject {
        guard let record = try await session.record(id: id), record["t"]?.stringValue == VaultRecordType.conversation else {
            throw VaultError.missingObject(key: id)
        }
        return record
    }

    private func patch(_ chatId: String, _ build: (VaultJSONObject, inout VaultRecordPatch) throws -> Void) async throws {
        let record = try await requireConversation(chatId)
        var patch = VaultRecordPatch()
        try build(record, &patch)
        try await session.stagePatch(record, itemType: VaultRecordType.conversation, patch: patch, onDivergence: .overwrite)
    }

    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat {
        let now = VaultRecordMapping.date(session.now())
        return try await create(Chat(
            id: UUID().uuidString.lowercased(), userId: session.uid, kind: kind, title: title, createdAt: now,
            lastMessageAt: now, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId))
    }

    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        let now = VaultRecordMapping.date(session.now())
        return try await create(Chat(
            id: UUID().uuidString.lowercased(), userId: session.uid, kind: .voice, title: title, createdAt: now,
            lastMessageAt: now, interviewId: interviewId, interviewSection: section, interviewItem: item,
            interviewSectionDone: false))
    }

    func appendMessage(_ message: ChatMessage, to chatId: String) async throws {
        let conversation = try await requireConversation(chatId)
        let voice = conversation["kind"]?.stringValue == "voice"
        let sessionId = conversation["sessions"]?.arrayValue?.last?["sessionId"]?.stringValue
        let sealed = try VaultRecordMapping.message(message, voice: voice, sessionId: sessionId, key: try session.key())
        try await session.stage([.appendMessages(conversationId: chatId, messages: [sealed], onlyIfEmpty: false)])
    }

    func updateChatTitle(id: String, title: String) async throws {
        let sealed = try session.key().seal(title, aad: VaultRecordMapping.chatTitleAAD)
        try await patch(id) { _, patch in patch.fields = [("title", sealed)] }
    }

    func deleteChat(id: String) async throws {
        try await session.stage([.delete(id: id, itemType: VaultRecordType.conversation, deletedAtMs: session.now())])
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        try await patch(chatId) { record, patch in
            let current = record["interview"]?.objectValue
            patch.set["interview"] = VaultRecordMapping.interview(
                id: current?["id"]?.stringValue, section: current?["section"]?.stringValue,
                item: item ?? current?["item"]?.stringValue, sectionDone: sectionDone)
        }
    }

    func reserveRecordingKey(chatId: String, key: String) async throws {
        guard let ref = VaultRecordMapping.ref(forStorageKey: key, uid: session.uid) else {
            throw VaultError.format("Recording key is outside the account root")
        }
        try await patch(chatId) { _, patch in patch.meta["pendingRecordingKey"] = .string(ref) }
    }

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        guard let ref = VaultRecordMapping.ref(forStorageKey: recordingPath, uid: session.uid) else {
            throw VaultError.format("Recording key is outside the account root")
        }
        try await patch(chatId) { record, patch in
            // One session per recording, named as the migrator names it: the reference without folder and extension.
            var name = ref.hasPrefix("voice/") ? String(ref.dropFirst("voice/".count)) : ref
            if let dot = name.lastIndex(of: "."), !name[dot...].contains("/") { name = String(name[..<dot]) }
            let sessions = (record["sessions"]?.arrayValue ?? []).filter { $0["sessionId"]?.stringValue != name }
            patch.set["sessions"] = .array(sessions + [VaultRecordMapping.session(
                id: name, startedAtMs: record["createdAtMs"]?.safeInt ?? 0, recordingRef: ref, durationSec: durationSeconds)])
            patch.meta["pendingRecordingKey"] = .null
        }
    }
}
