import Foundation

// Work on LF-delimited bytes. Swift Character treats CRLF as one character.
// Existing blocks stay byte-for-byte intact when appending.
struct MarkdownTurn {
    let marker: VaultJSONObject
    let text: String
    private static let prefix = Array("<!--argo-message:".utf8)

    private static func reserved(_ line: ArraySlice<UInt8>) -> Bool {
        line.drop(while: { $0 == 92 }).starts(with: prefix)
    }

    static func read(_ body: String) throws -> [Self] {
        if body.isEmpty { return [] }
        let lines = Array(body.utf8).split(separator: 10, omittingEmptySubsequences: false)
        guard lines.last?.isEmpty == true else { throw MarkdownFile.invalid }
        var seen = Set<String>(), result = [Self]()
        var i = 0
        while i < lines.count - 1 {
            let line = lines[i]
            guard line.starts(with: prefix), line.suffix(3).elementsEqual("-->".utf8),
                  let fields = try VaultJSON.parse(Data(line.dropFirst(prefix.count).dropLast(3))).objectValue,
                  fields["text"] == nil, let id = fields["id"]?.stringValue,
                  id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil,
                  seen.insert(id).inserted, fields["author"]?.stringValue?.isEmpty == false,
                  let at = fields["atMs"]?.safeInt, at >= 0,
                  fields["meta"] == nil || fields["meta"]?.objectValue != nil else { throw MarkdownFile.invalid }
            i += 1
            let start = i
            var bytes = [UInt8]()
            while i < lines.count - 1 && !lines[i].starts(with: prefix) {
                let part = lines[i]
                bytes.append(contentsOf: reserved(part) ? part.dropFirst() : part)
                bytes.append(10)
                i += 1
            }
            guard i >= start + 2, lines[i-1].isEmpty else { throw MarkdownFile.invalid }
            result.append(Self(marker: fields, text: String(decoding: bytes.dropLast(2), as: UTF8.self)))
        }
        return result
    }

    func block() -> String {
        let json = VaultJSON.object(marker).encodedString().replacingOccurrences(of: "--", with: "\\u002d\\u002d")
        var bytes = Array("<!--argo-message:\(json)-->\n".utf8)
        for line in Array(text.utf8).split(separator: 10, omittingEmptySubsequences: false) {
            if Self.reserved(line) { bytes.append(92) }
            bytes.append(contentsOf: line)
            bytes.append(10)
        }
        bytes.append(10)
        return String(decoding: bytes, as: UTF8.self)
    }

    func model() throws -> ChatMessage {
        guard let role = MessageRole(rawValue: marker["author"]!.stringValue!) else { throw MarkdownFile.invalid }
        let meta = marker["meta"]
        func decode<T: Decodable>(_ name: String) -> T? {
            guard let value = meta?[name]?.stringValue else { return nil }
            return try? JSONDecoder().decode(T.self, from: Data(value.utf8))
        }
        let sources = (meta?["sources"]?.arrayValue ?? []).map { s in
            MessageSource(journalId: s["journalId"]?.stringValue ?? "", snippet: s["snippet"]?.stringValue ?? "",
                title: s["title"]?.stringValue ?? "", type: s["type"]?.stringValue ?? "",
                date: s["date"]?.stringValue ?? "", score: s["score"]?.doubleValue ?? 0)
        }
        var message = ChatMessage(id: marker["id"]!.stringValue!, role: role, text: text,
            createdAt: VaultRecordMapping.date(marker["atMs"]!.safeInt!), sources: sources.isEmpty ? nil : sources,
            voiceSequence: meta?["voiceSequence"]?.safeInt, modelUsage: decode("modelUsage"), promptDetails: decode("promptDetails"))
        message.imageRef = meta?["attachments"]?.arrayValue?.first(where: { $0["kind"] == "image" })?["ref"]?.stringValue
        message.promptDetailsExceededStorageLimit = meta?["promptDetailsExceededStorageLimit"]?.boolValue
        return message
    }

    static func make(_ m: ChatMessage, session: String?) throws -> Self {
        var meta: VaultJSONObject = ["inputMode": session == nil ? "typed" : "voice",
            "sessionId": VaultJSON(optional: session), "voiceSequence": VaultJSON(optional: m.voiceSequence),
            "sources": try VaultJSON.parse(JSONEncoder().encode(m.sources ?? [])), "attachments": []]
        if let ref = m.imageRef {
            meta["attachments"] = [VaultAttachment(role: "original", kind: "image", ref: ref).json]
        }
        if let usage = m.modelUsage { meta["modelUsage"] = .string(String(decoding: try JSONEncoder().encode(usage), as: UTF8.self)) }
        if let prompt = m.promptDetails { meta["promptDetails"] = .string(String(decoding: try JSONEncoder().encode(prompt), as: UTF8.self)) }
        if let flag = m.promptDetailsExceededStorageLimit { meta["promptDetailsExceededStorageLimit"] = .bool(flag) }
        return Self(marker: ["id": .string(m.id), "author": .string(m.role.rawValue),
            "atMs": .int(VaultRecordMapping.ms(m.createdAt)), "meta": .object(meta)], text: m.text)
    }
}

@MainActor
final class MarkdownChats: ChatRepository {
    typealias Head = MarkdownRepository.Head
    private static let changed = Notification.Name("ArgoMarkdownChatChanged")
    private static let launch = UUID().uuidString
    let files: MarkdownRepository
    let uid: String
    init(_ journals: MarkdownJournalRepository) {
        files = journals.files
        uid = journals.uid
    }

    private func model(_ file: MarkdownFile) throws -> Chat {
        let h = file.header
        var source = h["meta"]?["source"]?.objectValue ?? [:]
        source["t"] = "conversation"
        for name in ["id","createdAtMs","updatedAtMs"] { source[name] = h[name] }
        let key = try files.key()
        guard var chat = VaultRecordMapping.chat(source, uid: uid, key: key) else { throw MarkdownFile.invalid }
        chat.title = h["title"]!.stringValue!
        chat.rawTranscript = h["meta"]?["extra"]?["rawTranscript"]?.stringValue
        return chat
    }

    private func find(_ heads: [String: Head], _ id: String) throws -> Head {
        guard let base = heads.values.first(where: { !$0.file.deleted && $0.file.header["kind"] == "conversation"
            && $0.file.header["id"] == .string(id) }) else { throw ConversationHistoryError.incomplete }
        return base
    }

    private func base(_ id: String, writing: Bool = false) async throws -> Head {
        if writing, try files.pending().isEmpty {
            let heads = try files.reopen()
            if let cached = try? find(heads, id) { return cached }
        }
        for conflict in try await files.resume() where conflict.draft.file.header["kind"] == "conversation"
            && conflict.draft.file.header["id"] == .string(id) { throw conflict }
        let current = try find(await files.refresh(), id)
        // A process exit before hang-up leaves only encrypted turn files.
        // Recover those on the next open, without consuming a running call.
        let prior = try staged(id).filter { !$0.0.lastPathComponent.hasSuffix(Self.launch) }
        guard !prior.isEmpty else { return current }
        let next = try adding(prior.map { $0.1 }, to: current.file)
        var saved = current
        if next.body.utf8.count != current.file.body.utf8.count {
            saved = try await files.retry(files.stage(next, base: current))
        }
        for (url, _) in prior { try? FileManager.default.removeItem(at: url) }
        return saved
    }

    func fetchMessages(chatId: String) async throws -> [ChatMessage] {
        try await MarkdownTurn.read(base(chatId).file.body).map { try $0.model() }
    }

    func prepareHostedChat(chatId: String) async throws {
        let head = try await base(chatId)
        guard head.file.header["meta"]?["source"]?["localModelId"]?.stringValue == nil else { throw MarkdownFile.invalid }
    }

    func fetchAllChatsWithSource() async throws -> (chats: [Chat], isFromServer: Bool) {
        _ = try await files.resume()
        let rows = try await files.refresh().values.filter { !$0.file.deleted && $0.file.header["kind"] == "conversation" }
            .map { try model($0.file) }.sorted { $0.lastMessageAt > $1.lastMessageAt }
        return (rows, true)
    }

    private func watch<T>(_ load: @escaping @MainActor () async throws -> T) -> AsyncStream<T> {
        AsyncStream { out in
            let task = Task { @MainActor in
                while !Task.isCancelled {
                    if let value = try? await load(), !Task.isCancelled { out.yield(value) }
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                }
            }
            let observer = NotificationCenter.default.addObserver(forName: Self.changed, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    if let value = try? await load() { out.yield(value) }
                }
            }
            out.onTermination = { _ in
                task.cancel()
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
    func chats() -> AsyncStream<[Chat]> { watch { try await self.fetchAllChatsWithSource().chats } }
    func messages(chatId: String) -> AsyncStream<[ChatMessage]> { watch { try await self.fetchMessages(chatId: chatId) } }
    func window(_ scope: ChatWindow) -> AsyncStream<ChatPage> {
        watch {
            let all = try await self.fetchAllChatsWithSource().chats
            let rows: [Chat]
            switch scope {
            case .single(let id): rows = all.filter { $0.id == id }
            case .today(let zone):
                var calendar = Calendar.current
                calendar.timeZone = zone
                rows = all.filter { calendar.isDateInToday($0.lastMessageAt) }
            case .page(let cursor): rows = cursor == nil ? all : []
            }
            return ChatPage(chats: rows, next: nil)
        }
    }

    private func create(_ chat: Chat) async throws -> Chat {
        var source = try VaultRecordMapping.conversationRecord(chat, key: files.key()).json
        source["fields"] = nil
        source["batchCount"] = nil
        let file = MarkdownFile(header: ["format": "argo-md/1", "kind": "conversation", "id": .string(chat.id),
            "title": .string(chat.title), "createdAtMs": source["createdAtMs"]!, "updatedAtMs": source["updatedAtMs"]!,
            "assets": [], "meta": ["source": .object(source)]], body: "")
        _ = try await files.retry(files.stage(file))
        NotificationCenter.default.post(name: Self.changed, object: nil)
        return chat
    }
    func createCompanionChat(kind: ChatKind, name: String, personaId: String, sharing: Bool, save: Bool, journalId: String?, journalTitle: String?) async throws -> Chat {
        let now = Date()
        let prefix = !save ? "temporary-companion-" : (kind == .voice ? "live-" : "companion-")
        var chat = Chat(id: prefix + UUID().uuidString.lowercased(), userId: uid,
                        kind: kind, title: name, createdAt: now, lastMessageAt: now)
        chat.personaId = personaId
        chat.companionSharing = sharing
        chat.journalId = sharing ? journalId : nil
        chat.journalTitle = sharing ? journalTitle : nil
        guard save else { return chat }
        return try await create(chat)
    }

    func createChat(kind: ChatKind, title: String, journalId: String?, journalTitle: String?, mirrorId: String?) async throws -> Chat {
        let now = Date()
        return try await create(Chat(
            id: (kind == .voice ? "live-" : "") + UUID().uuidString.lowercased(), userId: uid, kind: kind, title: title, createdAt: now,
            lastMessageAt: now, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId))
    }

    func createInterviewChat(title: String, interviewId: String, section: String, item: String) async throws -> Chat {
        let now = Date()
        return try await create(Chat(
            id: "live-" + UUID().uuidString.lowercased(), userId: uid, kind: .voice, title: title, createdAt: now,
            lastMessageAt: now, interviewId: interviewId, interviewSection: section, interviewItem: item,
            interviewSectionDone: false))
    }

    private func adding(_ messages: [ChatMessage], to file: MarkdownFile) throws -> MarkdownFile {
        var next = file
        let turns = try MarkdownTurn.read(file.body)
        let voice = file.header["meta"]?["source"]?["kind"] == "voice"
        for m in messages {
            if let old = turns.first(where: { $0.marker["id"] == .string(m.id) }) {
                guard old.marker["author"] == .string(m.role.rawValue), old.text.utf8.elementsEqual(m.text.utf8)
                else { throw ConversationHistoryError.incomplete }
                continue
            }
            if m.id == "opening" && !next.body.isEmpty { continue }
            if let ref = m.imageRef {
                let pair = try files.prepared(ref)
                var meta = next.header["meta"]?.objectValue ?? [:]
                meta["assetLinks"] = .array((meta["assetLinks"]?.arrayValue ?? []) + [.string("![image](../" + ref + ")")])
                next.header["meta"] = .object(meta)
                next.header["assets"] = .array(next.assets + [pair.asset])
            }
            next.body += try MarkdownTurn.make(m, session: voice ? file.header["id"]?.stringValue : nil).block()
            next.header["updatedAtMs"] = .int(max(next.header["updatedAtMs"]!.safeInt!, VaultRecordMapping.ms(m.createdAt)))
        }
        return next
    }

    func appendMessage(_ message: ChatMessage, to chatId: String) async throws {
        let prior = try await base(chatId, writing: true)
        let next = try adding([message], to: prior.file)
        if next.body.utf8.count == prior.file.body.utf8.count { return }
        let uploads = try message.imageRef.map { [try files.prepared($0).upload] } ?? []
        do { _ = try await files.retry(files.stage(next, base: prior, uploads: uploads)) }
        catch let conflict as MarkdownRepository.Conflict {
            guard let live = conflict.current?.file, !live.deleted,
                  live.body.utf8.starts(with: prior.file.body.utf8) else { throw conflict }
            _ = try await files.resolve(conflict, replacement: adding([message], to: live))
        }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func deleteChat(id: String) async throws {
        let prior = try await base(id, writing: true)
        _ = try await files.retry(files.stage(nil, base: prior))
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func updateChatTitle(id: String, title: String) async throws {
        let prior = try await base(id, writing: true)
        var file = prior.file
        file.header["title"] = .string(title)
        file.header["updatedAtMs"] = .int(max(file.header["updatedAtMs"]!.safeInt!, VaultRecordMapping.ms(Date())))
        _ = try await files.retry(files.stage(file, base: prior))
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func updateInterviewProgress(chatId: String, item: String?, sectionDone: Bool) async throws {
        let prior = try await base(chatId, writing: true)
        var file = prior.file
        guard var meta = file.header["meta"]?.objectValue, var source = meta["source"]?.objectValue,
              var interview = source["interview"]?.objectValue else { throw MarkdownFile.invalid }
        if let item { interview["item"] = .string(item) }
        interview["sectionDone"] = .bool(sectionDone)
        source["interview"] = .object(interview)
        meta["source"] = .object(source)
        file.header["meta"] = .object(meta)
        _ = try await files.retry(files.stage(file, base: prior))
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    // Keep finalized speech encrypted even if the call terminates before hang-up.
    private func voiceScope(_ id: String) -> String {
        "turn-" + VaultHash.sha256Hex(Data((files.directory.lastPathComponent + "|" + id).utf8)) + "-"
    }

    func stageVoiceTurn(_ message: ChatMessage, chatId: String) throws {
        _ = try find(files.reopen(), chatId)
        let name = voiceScope(chatId) + VaultHash.sha256Hex(Data(message.id.utf8)) + "-" + Self.launch
        let data = try JSONEncoder().encode(message)
        let sealed = try files.key().seal(data.base64EncodedString(), aad: name)
        let target = files.directory.appendingPathComponent(name)
        #if os(macOS)
        // The command-line interoperability peer runs outside iOS Data Protection.
        try Data(sealed.json.encodedString().utf8).write(to: target, options: .atomic)
        #else
        try Data(sealed.json.encodedString().utf8).write(to: target, options: [.atomic, .completeFileProtection])
        #endif
    }

    private func staged(_ id: String) throws -> [(URL, ChatMessage)] {
        let key = try files.key()
        return try FileManager.default.contentsOfDirectory(at: files.directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(voiceScope(id)) }.map { url -> (URL, ChatMessage) in
                guard let field = VaultSealedField(json: try VaultJSON.parse(Data(contentsOf: url))),
                      field.aad == url.lastPathComponent, let bytes = Data(base64Encoded: try key.open(field)) else {
                    throw MarkdownFile.invalid
                }
                return (url, try JSONDecoder().decode(ChatMessage.self, from: bytes))
            }.sorted { ChatMessage.transcriptOrder($0.1, $1.1) }
    }

    func finishLiveCall(_ chat: Chat, recording: VoiceCallRecording?) async throws {
        guard chat.userId == uid, !chat.isTemporary else { throw MarkdownFile.invalid }
        var pair: (asset: VaultJSON, upload: VaultJSON)?
        if let recording {
            guard let size = try recording.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= 7 * 1024 * 1024 else { throw MarkdownFile.invalid }
            pair = try files.attachment(Data(contentsOf: recording.fileURL), name: "recording.m4a", mime: "audio/mp4")
        }
        try await finish(chat.id, pair, recording?.durationSeconds)
    }

    func reserveRecordingKey(chatId: String, key: String) async throws {
        guard let ref = VaultRecordMapping.ref(forStorageKey: key, uid: uid) else { throw MarkdownFile.invalid }
        _ = try files.prepared(ref)
    }

    func updateRecording(chatId: String, recordingPath: String, durationSeconds: Double) async throws {
        guard let ref = VaultRecordMapping.ref(forStorageKey: recordingPath, uid: uid) else { throw MarkdownFile.invalid }
        try await finish(chatId, files.prepared(ref), durationSeconds)
    }

    private func finish(_ id: String, _ pair: (asset: VaultJSON, upload: VaultJSON)?, _ duration: Double?) async throws {
        let prior = try find(files.reopen(), id)
        let pending = try staged(id)
        var file = try adding(pending.map { $0.1 }, to: prior.file)
        if let pair {
            guard let digest = pair.asset["digest"]?.stringValue else { throw MarkdownFile.invalid }
            var meta = file.header["meta"]?.objectValue ?? [:]
            var source = meta["source"]?.objectValue ?? [:]
            var sessions = source["sessions"]?.arrayValue ?? []
            sessions.append(VaultRecordMapping.session(id: id, startedAtMs: file.header["createdAtMs"]!.safeInt!,
                                                      recordingRef: "assets/" + digest, durationSec: duration))
            source["sessions"] = .array(sessions)
            meta["source"] = .object(source)
            meta["assetLinks"] = .array((meta["assetLinks"]?.arrayValue ?? []) + [.string("[recording](../assets/\(digest))")])
            file.header["meta"] = .object(meta)
            file.header["assets"] = .array(file.assets + [pair.asset])
        }
        let op = try files.stage(file, base: prior, uploads: pair.map { [$0.upload] } ?? [])
        // The encrypted operation now owns the complete transcript and uploads.
        for (url, _) in pending { try? FileManager.default.removeItem(at: url) }
        _ = try await files.retry(op)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
}
