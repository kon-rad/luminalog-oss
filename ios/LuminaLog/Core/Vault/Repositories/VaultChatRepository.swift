import Foundation

/// `ChatRepository` on a vault account. A conversation is one record; its
/// messages are stored in batches of at most 50, and a new turn is staged as
/// "append these messages", so turns written on two devices merge by message ID.
@MainActor
final class VaultChatRepository: ChatRepository {

    let session: VaultSession
    /// Where a voice turn is written before it is staged. Nil skips the file (tests of other behaviour).
    private let voiceTurnDirectory: URL?
    /// The voice turns being staged, in the order they were spoken.
    private var voiceTail: Task<Void, Never>?

    private let combineCalls: Bool
    private var live: [String: Chat] = [:]

    init(session: VaultSession, voiceTurnDirectory: URL? = nil, combineCalls: Bool = false) {
        self.combineCalls = combineCalls && voiceTurnDirectory != nil
        self.session = session
        self.voiceTurnDirectory = voiceTurnDirectory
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
        if let chat = live[id] { return chat }
        guard let record = try await session.record(id: id) else { return nil }
        return try await decode([record]).first
    }

    /// The messages of one conversation, oldest first. `strict` throws instead of leaving anything out.
    private func loadMessages(_ chatId: String, strict: Bool = false) async throws -> [ChatMessage] {
        // A turn spoken a moment ago is part of the conversation.
        await voiceTail?.value
        guard let found = try await session.conversation(id: chatId) else {
            if strict { throw ConversationHistoryError.incomplete }
            return []
        }
        let key = try session.key()
        let decoded = found.messages.compactMap { VaultRecordMapping.chatMessage($0, key: key) }
        if strict && decoded.count != found.messages.count { throw ConversationHistoryError.incomplete }
        return decoded.sorted(by: ChatMessage.transcriptOrder)
    }

    func window(_ scope: ChatWindow) -> AsyncStream<ChatPage> {
        session.live(types: [VaultRecordType.conversation, VaultRecordType.messages], isRelevant: { ids in
            if case .single(let id) = scope { return ids.contains { $0 == id || $0.hasPrefix(id + "#") } }
            return true
        }) { [weak self] in
            guard let self else { return ChatPage(chats: [], next: nil) }
            switch scope {
            case .single(let id):
                let chat = try await self.loadChat(id)
                return ChatPage(chats: [chat].compactMap { $0 }, next: nil)
            case .page(let before):
                let page = try await self.session.timelinePage(.conversation, before: before, live: true)
                return ChatPage(chats: try await self.decode(page.records), next: page.next)
            case .today(let zone):
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = zone
                let start = calendar.startOfDay(for: VaultRecordMapping.date(self.session.now()))
                var chats: [Chat] = []
                var cursor: String?
                repeat {
                    try Task.checkCancellation()
                    let page = try await self.session.timelinePage(.conversation, before: cursor, live: true)
                    let batch = try await self.decode(page.records)
                    chats += batch.filter { $0.lastMessageAt >= start }
                    if batch.contains(where: { $0.lastMessageAt < start }) { break }
                    cursor = page.next
                } while cursor != nil
                return ChatPage(chats: chats, next: nil)
            }
        }
    }

    func chats() -> AsyncStream<[Chat]> {
        session.live(types: [VaultRecordType.conversation, VaultRecordType.messages], isRelevant: { _ in true }) { [weak self] in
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

    func messageCount(chatId: String) async throws -> Int {
        guard let conversation = try await session.conversation(id: chatId) else {
            throw ConversationHistoryError.incomplete
        }
        return conversation.messages.count
    }

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        try await loadMessages(chatId)
    }

    func fetchChat(id: String) async throws -> Chat? {
        try await loadChat(id)
    }

    func prepareHostedChat(chatId: String) async throws {
        // Hosted turns require the parent in the catalog. Retry a pending
        // creation here so opening the screen never waits for the sync queue.
        guard await session.overlay().created.contains(chatId) else { return }
        await session.engine.drain()
        try Task.checkCancellation()
        if await session.overlay().created.contains(chatId) {
            throw ConversationHistoryError.pendingSync
        }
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
        if combineCalls && chat.kind == .voice {
            var draft = chat
            draft.id = "live-" + chat.id
            try saveDraft(draft)
            return draft
        }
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

    func createCompanionChat(kind: ChatKind, name: String, personaId: String, sharing: Bool, save: Bool, journalId: String?, journalTitle: String?) async throws -> Chat {
        let now = VaultRecordMapping.date(session.now())
        let prefix = !save ? "temporary-companion-" : (kind == .voice && combineCalls ? "" : "companion-")
        var chat = Chat(id: prefix + UUID().uuidString.lowercased(), userId: session.uid,
                        kind: kind, title: name, createdAt: now, lastMessageAt: now)
        chat.personaId = personaId
        chat.companionSharing = sharing
        chat.journalId = sharing ? journalId : nil
        chat.journalTitle = sharing ? journalTitle : nil
        guard save else { return chat }
        let created = try await create(chat)
        // Text waits at inference time. Live calls are saved on hang-up.
        if kind == .voice && !created.id.hasPrefix("live-") { await session.engine.drain() }
        return created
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

    // MARK: - Voice turns
    //
    // The call screen finalizes a turn from synchronous code and must know at
    // once that the turn cannot be lost. Staging with the sync engine is
    // asynchronous, so the turn is first written to a file on this device,
    // sealed under the data key, and only then staged. The file is removed
    // once the pending store holds the turn. A file left behind by a crash is
    // staged at the next session start. Staging the same turn twice is
    // harmless: messages merge by ID.

    private func voiceTurnFolder(_ chatId: String) -> URL? {
        voiceTurnDirectory?.appendingPathComponent(
            String(VaultHash.sha256Hex(Data(chatId.utf8)).prefix(32)), isDirectory: true)
    }

    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws {
        if session.disposed { throw VaultCatalogError.accountChanged }
        let key = try session.key()
        var file: URL?
        if let folder = voiceTurnFolder(chatId) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let payload = try JSONEncoder().encode(message).base64EncodedString()
            let sealed = try key.sealEnvelope(payload, aad: "voice.pending." + chatId)
            let json: VaultJSON = ["chatId": .string(chatId), "env": VaultEnvelope.json(sealed)]
            let target = folder.appendingPathComponent(message.id)
            try Data(json.encodedString().utf8).write(
                to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            file = target
        }
        if live[chatId] == nil { stageInOrder(message, chatId: chatId, file: file) }
    }

    private func saveDraft(_ chat: Chat) throws {
        guard !session.disposed, let folder = voiceTurnFolder(chat.id) else { throw VaultCatalogError.accountChanged }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let payload = try JSONEncoder().encode(chat).base64EncodedString()
        let sealed = try session.key().sealEnvelope(payload, aad: "voice.draft." + chat.id)
        let json: VaultJSON = ["chatId": .string(chat.id), "env": VaultEnvelope.json(sealed)]
        try Data(json.encodedString().utf8).write(to: folder.appendingPathComponent(".call"),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        live[chat.id] = chat
    }

    /// The call and every turn stay sealed on this device until hang-up.
    func finishLiveCall(_ chat: Chat, recording: VoiceCallRecording?) async throws {
        guard chat.userId == session.uid else { throw VaultCatalogError.accountChanged }
        try await finishLiveCall(chat.id, recording: recording)
    }

    func finishLiveCall(_ id: String, recording: VoiceCallRecording?) async throws {
        guard !session.disposed, var chat = live[id], chat.userId == session.uid,
              let folder = voiceTurnFolder(id) else { throw VaultCatalogError.accountChanged }
        let key = try session.key()
        let fm = FileManager.default
        let audio = folder.appendingPathComponent(".audio")
        if let recording {
            let temp = folder.appendingPathComponent(".encrypting")
            defer { try? fm.removeItem(at: temp) }
            try MediaCipher(key: key.symmetricKey).encryptFile(at: recording.fileURL, to: temp)
            try fm.moveItem(at: temp, to: audio)
            chat.recordingDurationSeconds = recording.durationSeconds
            try saveDraft(chat)
        }
        let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let messages = try files.map { file -> ChatMessage in
            let json = try VaultJSON.parse(Data(contentsOf: file))
            guard json["chatId"]?.stringValue == id, let envelope = VaultEnvelope.field(json["env"]),
                  let raw = Data(base64Encoded: try key.openEnvelope(envelope, aad: "voice.pending." + id)) else {
                throw VaultError.format("Unreadable call turn")
            }
            let message = try JSONDecoder().decode(ChatMessage.self, from: raw)
            guard message.id == file.lastPathComponent else { throw VaultError.format("Mismatched call turn") }
            return message
        }.sorted(by: ChatMessage.transcriptOrder)
        var draft = try VaultRecordMapping.conversationRecord(chat, key: key)
        var objects: [(key: String, bytes: Data)] = []
        if fm.fileExists(atPath: audio.path) {
            let ref = VaultFormat.newObjectKey()
            objects.append((ref, try Data(contentsOf: audio)))
            draft.json["sessions"] = .array([VaultRecordMapping.session(id: id,
                startedAtMs: VaultRecordMapping.ms(chat.createdAt), recordingRef: ref, durationSec: chat.recordingDurationSeconds)])
        }
        if !messages.isEmpty || !objects.isEmpty {
            let sealed = try messages.map { try VaultRecordMapping.message($0, voice: true, sessionId: id, key: key) }
            let create = VaultUpsert(id: id, itemType: VaultRecordType.conversation, baseRev: nil,
                                     result: draft.json, patch: nil, onDivergence: .overwrite)
            _ = try await session.engine.enqueue([.upsert(create),
                .appendMessages(conversationId: id, messages: sealed, onlyIfEmpty: false)], objects: objects)
        }
        live[id] = nil
        try fm.removeItem(at: folder)
    }

    private func stageInOrder(_ message: ChatMessage, chatId: String, file: URL?) {
        let previous = voiceTail
        voiceTail = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                try await self.appendMessage(message, to: chatId)
            } catch VaultError.missingObject {
                // The conversation was deleted: its turns go with it.
            } catch {
                // Kept in the file and staged at the next session start.
                return
            }
            if let file { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Stage the voice turns an earlier session wrote to disk and could not stage. Returns how many were found.
    @discardableResult
    func replayStagedVoiceTurns() async -> Int {
        guard let voiceTurnDirectory, let key = try? session.key(),
              let folders = try? FileManager.default.contentsOfDirectory(
                at: voiceTurnDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return 0 }
        var found: [(message: ChatMessage, chatId: String, file: URL)] = []
        for folder in folders {
            let draft = folder.appendingPathComponent(".call")
            if FileManager.default.fileExists(atPath: draft.path) {
                // Never split an interrupted call into turn-by-turn saves.
                do {
                    let json = try VaultJSON.parse(Data(contentsOf: draft))
                    guard let id = json["chatId"]?.stringValue, live[id] == nil,
                          voiceTurnFolder(id)?.path == folder.path, let envelope = VaultEnvelope.field(json["env"]),
                          let raw = Data(base64Encoded: try key.openEnvelope(envelope, aad: "voice.draft." + id)) else { continue }
                    let chat = try JSONDecoder().decode(Chat.self, from: raw)
                    guard chat.userId == session.uid, chat.id == id else { continue }
                    // If termination fell between durable enqueue and cleanup,
                    // the pending overlay or the catalog already owns this call.
                    if try await session.record(id: id) != nil {
                        try FileManager.default.removeItem(at: folder)
                        continue
                    }
                    live[id] = chat
                    try await finishLiveCall(id, recording: nil)
                } catch { continue } // Keep the sealed draft for recovery.
                continue
            }
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for file in files {
                guard let data = try? Data(contentsOf: file), let json = try? VaultJSON.parse(data),
                      let chatId = json["chatId"]?.stringValue, let envelope = VaultEnvelope.field(json["env"]),
                      let payload = try? key.openEnvelope(envelope, aad: "voice.pending." + chatId),
                      let raw = Data(base64Encoded: payload),
                      let message = try? JSONDecoder().decode(ChatMessage.self, from: raw),
                      message.id == file.lastPathComponent else { continue }
                found.append((message, chatId, file))
            }
        }
        for turn in found.sorted(by: { ChatMessage.transcriptOrder($0.message, $1.message) }) {
            stageInOrder(turn.message, chatId: turn.chatId, file: turn.file)
        }
        await voiceTail?.value
        return found.count
    }

    func updateChatTitle(id: String, title: String) async throws {
        let sealed = try session.key().seal(title, aad: VaultRecordMapping.chatTitleAAD)
        try await patch(id) { _, patch in patch.fields = [("title", sealed)] }
    }

    func deleteChat(id: String) async throws {
        try await session.stage([.delete(id: id, itemType: VaultRecordType.conversation, deletedAtMs: session.now())])
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        if var chat = live[chatId] {
            chat.interviewItem = item ?? chat.interviewItem
            chat.interviewSectionDone = sectionDone
            try saveDraft(chat)
            return
        }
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
