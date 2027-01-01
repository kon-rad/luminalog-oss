import Foundation

// Vault records to the models the app renders, and back.
//
// Record IDs, field names and AAD strings are the ones the web repositories
// and the migrator write, so each client reads what the other wrote:
//
//   entry fields        title, content, promptText, summary.text, insights.text,
//                       cognitiveMap.data (AAD `journals.<name>`), prompts with
//                       AAD `journals.prompts.items.<index>`
//   entry meta          sourceType, summary, insights, prompts, cognitiveMap
//                       (generation times and models), contentEditedAtMs,
//                       editHistory, emotion, handwritingTranscription,
//                       transcriptStatus
//   entry types         text, voice, video, photo, handwriting
//   conversation        fields title and rawTranscript (AAD `chats.<name>`),
//                       journalId, mirrorId, interview, sessions, batchCount
//   message             text (AAD `messages.text`), sources with AAD
//                       `messages.sources.<index>.snippet|title`, modelUsage,
//                       promptDetails
//
// Decoding fails closed, like the Firestore mapping: an entry whose title or
// content does not decrypt is dropped, optional AI text falls back to empty,
// a message whose text does not decrypt is dropped.

enum VaultRecordMapping {

    enum EntryField {
        static let title = "title"
        static let content = "content"
        static let summary = "summary.text"
        static let insights = "insights.text"
        static let cognitiveMap = "cognitiveMap.data"
        static let promptText = "promptText"
        static let userText = [title, content]
    }

    static let chatTitleAAD = "chats.title"
    static let messageTextAAD = "messages.text"

    static func entryAAD(_ field: String) -> String { "journals." + field }
    static func promptAAD(_ index: Int) -> String { "journals.prompts.items.\(index)" }

    private static let entryTypeNames: [JournalType: String] = [
        .text: "text", .voice: "voice", .video: "video", .image: "photo", .hand: "handwriting",
    ]
    private static let entryTypes: [String: JournalType] = [
        "text": .text, "voice": .voice, "video": .video, "image": .image, "photo": .image, "hand": .hand,
        "handwriting": .hand,
    ]

    static func ms(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }
    static func date(_ ms: Int) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    private static func date(_ json: VaultJSON?) -> Date? { json?.safeInt.map(date) }

    /// The root-relative reference of a storage key of this account, or nil for a key outside its root.
    static func ref(forStorageKey key: String, uid: String) -> String? {
        let prefix = "users/\(uid)/"
        let ref = key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key
        return VaultRecord.isValidRef(ref) && !ref.hasPrefix("users/") ? ref : nil
    }

    /// The storage key the existing media routes expect for a root-relative vault reference.
    static func storageKey(forRef ref: String, uid: String) -> String { "users/\(uid)/\(ref)" }

    private static func openSafe(_ key: VaultKey, _ json: VaultJSON?) -> String {
        guard let field = VaultSealedField(json: json) else { return "" }
        return (try? key.open(field)) ?? ""
    }

    // MARK: - Entries

    static func attachment(_ item: MediaItem, uid: String) throws -> VaultAttachment {
        guard let ref = ref(forStorageKey: item.s3Key, uid: uid) else {
            throw VaultError.format("Media key is outside the account root")
        }
        var thumbnail: String?
        if let key = item.thumbnailS3Key {
            guard let thumbnailRef = self.ref(forStorageKey: key, uid: uid) else {
                throw VaultError.format("Thumbnail key is outside the account root")
            }
            thumbnail = thumbnailRef
        }
        return VaultAttachment(
            role: "original", kind: item.kind.rawValue, ref: ref, durationSec: item.durationSec, width: item.width,
            height: item.height, thumbnailRef: thumbnail)
    }

    private static func generationMeta(_ generatedAt: Date, _ model: String) -> VaultJSON {
        ["generatedAtMs": .int(ms(generatedAt)), "model": .string(model)]
    }

    static func cognitiveMapMeta(_ map: CognitiveMapGeneration) -> VaultJSON {
        ["generatedAtMs": .int(ms(map.generatedAt)), "model": .string(map.model), "version": .int(map.version)]
    }

    static func sealCognitiveMap(_ map: CognitiveMapGeneration, key: VaultKey) throws -> VaultSealedField {
        try key.seal(String(decoding: try JSONEncoder().encode(map.map), as: UTF8.self), aad: entryAAD(EntryField.cognitiveMap))
    }

    static func sealPrompts(_ prompts: AIPrompts, key: VaultKey) throws -> [VaultSealedField] {
        try prompts.items.enumerated().map { try key.seal($1, aad: promptAAD($0)) }
    }

    static func promptsMeta(_ prompts: AIPrompts) -> VaultJSON { generationMeta(prompts.generatedAt, prompts.model) }
    static func generationMeta(_ generation: AIGeneration) -> VaultJSON { generationMeta(generation.generatedAt, generation.model) }

    static func editHistory(_ history: [EditRecord]) -> VaultJSON {
        .array(history.map { ["editedAtMs": .int(ms($0.editedAt)), "fields": .array($0.fields.map { .string($0) })] })
    }

    private static func emotion(_ emotion: EmotionScore) -> VaultJSON {
        var object = VaultJSONObject([
            ("source", .string(emotion.source)),
            ("scores", .object(VaultJSONObject(emotion.scores.keys.sorted().map { ($0, .double(emotion.scores[$0]!)) }))),
            ("top", .array(emotion.top.map { ["name": .string($0.name), "score": .double($0.score)] })),
            ("model", .string(emotion.model)),
        ])
        if let scoredAt = emotion.scoredAt { object["scoredAtMs"] = .int(ms(scoredAt)) }
        return .object(object)
    }

    /// The plaintext members of `meta` an entry carries, apart from the generation times.
    static func entryMeta(_ entry: JournalEntry) -> VaultJSONObject {
        var meta = VaultJSONObject()
        meta["sourceType"] = .string(entry.type.rawValue)
        meta["contentEditedAtMs"] = entry.contentEditedAt.map { .int(ms($0)) } ?? .null
        meta["editHistory"] = editHistory(entry.editHistory)
        meta["emotion"] = entry.emotion.map(emotion) ?? .null
        meta["handwritingTranscription"] = entry.handwritingTranscription.map {
            ["modelId": .string($0.modelId), "promptId": .string($0.promptId)]
        } ?? .null
        meta["transcriptStatus"] = VaultJSON(optional: entry.transcriptStatus?.rawValue)
        return meta
    }

    /// A whole entry record for a new item.
    static func entryRecord(_ entry: JournalEntry, uid: String, key: VaultKey, incarnation: String) throws -> VaultRecordDraft {
        var fields: [(String, VaultSealedField)] = [
            (EntryField.title, try key.seal(entry.title, aad: entryAAD(EntryField.title))),
            (EntryField.content, try key.seal(entry.content, aad: entryAAD(EntryField.content))),
        ]
        var meta = entryMeta(entry)
        if let promptText = entry.promptText {
            fields.append((EntryField.promptText, try key.seal(promptText, aad: entryAAD(EntryField.promptText))))
        }
        if let summary = entry.summary {
            fields.append((EntryField.summary, try key.seal(summary.text, aad: entryAAD(EntryField.summary))))
            meta["summary"] = generationMeta(summary)
        }
        if let insights = entry.insights {
            fields.append((EntryField.insights, try key.seal(insights.text, aad: entryAAD(EntryField.insights))))
            meta["insights"] = generationMeta(insights)
        }
        if let map = entry.cognitiveMap {
            fields.append((EntryField.cognitiveMap, try sealCognitiveMap(map, key: key)))
            meta["cognitiveMap"] = cognitiveMapMeta(map)
        }
        var prompts: [VaultSealedField] = []
        if let set = entry.prompts {
            prompts = try sealPrompts(set, key: key)
            meta["prompts"] = promptsMeta(set)
        }
        var draft = VaultRecordDraft.entry(
            id: entry.id, createdAtMs: ms(entry.createdAt), updatedAtMs: ms(entry.updatedAt),
            entryType: entryTypeNames[entry.type] ?? entry.type.rawValue, fields: fields, prompts: prompts,
            wordCount: entry.wordCount, excludeFromShare: entry.excludeFromShare, meta: meta,
            attachments: try entry.media.map { try attachment($0, uid: uid) })
        draft.json["graph"] = ["incarnation": .string(incarnation), "generation": 1]
        return draft
    }

    /// Decode an entry record. Nil when the type is unknown or a required field does not decrypt.
    static func entry(_ record: VaultJSONObject, uid: String, key: VaultKey) -> JournalEntry? {
        guard record["t"]?.stringValue == VaultRecordType.entry, let id = record["id"]?.stringValue,
              let type = entryTypes[record["entryType"]?.stringValue ?? ""],
              let created = record["createdAtMs"]?.safeInt else { return nil }
        let fields = record["fields"]?.objectValue
        guard let titleField = VaultSealedField(json: fields?[EntryField.title]),
              let contentField = VaultSealedField(json: fields?[EntryField.content]),
              let title = try? key.open(titleField), let content = try? key.open(contentField) else { return nil }
        let meta = record["meta"]?.objectValue
        var entry = JournalEntry(
            id: id, userId: uid, type: type, title: title, createdAt: date(created),
            updatedAt: date(record["updatedAtMs"]?.safeInt ?? created), content: content,
            // Device vector indexes are not part of the vault; a committed entry is not waiting on one.
            vector: VectorState(status: .indexed, chunkCount: 0),
            wordCount: record["wordCount"]?.safeInt ?? 0,
            excludeFromShare: record["excludeFromShare"]?.boolValue ?? false)
        entry.contentEditedAt = date(meta?["contentEditedAtMs"])
        entry.editHistory = (meta?["editHistory"]?.arrayValue ?? []).compactMap { item in
            guard let at = item["editedAtMs"]?.safeInt else { return nil }
            return EditRecord(editedAt: date(at), fields: (item["fields"]?.arrayValue ?? []).compactMap(\.stringValue))
        }
        entry.media = (record["attachments"]?.arrayValue ?? []).compactMap { item in
            guard let attachment = VaultAttachment(json: item), let kind = MediaKind(rawValue: attachment.kind) else { return nil }
            return MediaItem(
                s3Key: storageKey(forRef: attachment.ref, uid: uid), kind: kind, durationSec: attachment.durationSec,
                width: attachment.width, height: attachment.height,
                thumbnailS3Key: attachment.thumbnailRef.map { storageKey(forRef: $0, uid: uid) })
        }
        let transcript = meta?["transcriptStatus"]?.stringValue
        entry.transcriptStatus = transcript == "done" ? .ready : transcript.flatMap(TranscriptStatus.init(rawValue:))
        entry.processingStatus = meta?["processingStatus"]?.stringValue.flatMap(ProcessingStatus.init(rawValue:))
        entry.processingError = meta?["processingError"]?.stringValue
        if fields?[EntryField.summary] != nil {
            entry.summary = AIGeneration(
                text: openSafe(key, fields?[EntryField.summary]),
                generatedAt: date(meta?["summary"]?["generatedAtMs"]) ?? entry.updatedAt,
                model: meta?["summary"]?["model"]?.stringValue ?? "")
        }
        if fields?[EntryField.insights] != nil {
            entry.insights = AIGeneration(
                text: openSafe(key, fields?[EntryField.insights]),
                generatedAt: date(meta?["insights"]?["generatedAtMs"]) ?? entry.updatedAt,
                model: meta?["insights"]?["model"]?.stringValue ?? "")
        }
        let prompts = record["prompts"]?.arrayValue ?? []
        if !prompts.isEmpty {
            entry.prompts = AIPrompts(
                items: prompts.map { openSafe(key, $0) },
                generatedAt: date(meta?["prompts"]?["generatedAtMs"]) ?? entry.updatedAt,
                model: meta?["prompts"]?["model"]?.stringValue ?? "")
        }
        if let field = VaultSealedField(json: fields?[EntryField.cognitiveMap]), let json = try? key.open(field),
           let map = try? JSONDecoder().decode(CognitiveMap.self, from: Data(json.utf8)) {
            entry.cognitiveMap = CognitiveMapGeneration(
                map: map, generatedAt: date(meta?["cognitiveMap"]?["generatedAtMs"]) ?? entry.updatedAt,
                model: meta?["cognitiveMap"]?["model"]?.stringValue ?? "",
                version: meta?["cognitiveMap"]?["version"]?.safeInt ?? 0)
        }
        if fields?[EntryField.promptText] != nil {
            entry.promptText = openSafe(key, fields?[EntryField.promptText])
        } else if let plain = meta?["promptText"]?.stringValue {
            entry.promptText = plain
        }
        if let raw = meta?["emotion"]?.objectValue {
            var scores: [String: Double] = [:]
            for pair in raw["scores"]?.objectValue?.pairs ?? [] {
                if let score = pair.value.doubleValue { scores[pair.key] = score }
            }
            let top: [EmotionScore.Pick] = (raw["top"]?.arrayValue ?? []).compactMap { item in
                guard let name = item["name"]?.stringValue, let score = item["score"]?.doubleValue else { return nil }
                return EmotionScore.Pick(name: name, score: score)
            }
            if !scores.isEmpty || !top.isEmpty {
                entry.emotion = EmotionScore(
                    source: raw["source"]?.stringValue ?? "", scores: scores, top: top,
                    model: raw["model"]?.stringValue ?? "", scoredAt: date(raw["scoredAtMs"]))
            }
        }
        if let handwriting = meta?["handwritingTranscription"], let modelId = handwriting["modelId"]?.stringValue,
           let promptId = handwriting["promptId"]?.stringValue {
            entry.handwritingTranscription = HandwritingTranscription(modelId: modelId, promptId: promptId)
        }
        return entry
    }

    // MARK: - Conversations

    static func interview(id: String?, section: String?, item: String?, sectionDone: Bool?) -> VaultJSON {
        [
            "id": VaultJSON(optional: id), "section": VaultJSON(optional: section), "item": VaultJSON(optional: item),
            "sectionDone": sectionDone.map { .bool($0) } ?? .null,
        ]
    }

    /// A whole conversation record for a new item.
    static func conversationRecord(_ chat: Chat, key: VaultKey) throws -> VaultRecordDraft {
        var draft = VaultRecordDraft.conversation(
            id: chat.id, createdAtMs: ms(chat.createdAt), updatedAtMs: ms(chat.lastMessageAt), kind: chat.kind.rawValue,
            fields: [("title", try key.seal(chat.title, aad: chatTitleAAD))], batchCount: 0)
        draft.json["journalId"] = VaultJSON(optional: chat.journalId)
        if let id = chat.personaId { draft.json["personaId"] = .string(id) }
        if let sharing = chat.companionSharing { draft.json["companionSharing"] = .bool(sharing) }
        draft.json["mirrorId"] = VaultJSON(optional: chat.mirrorId)
        if chat.interviewId != nil || chat.interviewSection != nil || chat.interviewItem != nil || chat.interviewSectionDone != nil {
            draft.json["interview"] = interview(
                id: chat.interviewId, section: chat.interviewSection, item: chat.interviewItem,
                sectionDone: chat.interviewSectionDone)
        }
        draft.json["links"] = []
        draft.json["meta"] = .object(VaultJSONObject())
        return draft
    }

    /// One voice session with its recording, in the shape the migrator writes.
    static func session(id: String, startedAtMs: Int, recordingRef: String?, durationSec: Double?) -> VaultJSON {
        let recording: VaultJSON = recordingRef.map {
            ["ref": .string($0), "cipher": "LLM1", "durationSec": durationSec.map { .double($0) } ?? .null,
             "sha256": .null, "bytes": .null]
        } ?? .null
        return ["sessionId": .string(id), "mode": "voice", "startedAtMs": .int(startedAtMs), "recording": recording]
    }

    /// Decode a conversation record. Fail-soft on the title.
    static func chat(_ record: VaultJSONObject, uid: String, key: VaultKey, journalTitle: String? = nil) -> Chat? {
        guard record["t"]?.stringValue == VaultRecordType.conversation, let id = record["id"]?.stringValue,
              let created = record["createdAtMs"]?.safeInt else { return nil }
        let fields = record["fields"]?.objectValue
        var chat = Chat(
            id: id, userId: uid, kind: record["kind"]?.stringValue == "voice" ? .voice : .text,
            title: openSafe(key, fields?["title"]), createdAt: date(created),
            lastMessageAt: date(record["updatedAtMs"]?.safeInt ?? created))
        if fields?["rawTranscript"] != nil { chat.rawTranscript = openSafe(key, fields?["rawTranscript"]) }
        chat.journalId = record["journalId"]?.stringValue
        chat.journalTitle = journalTitle
        chat.companionSharing = record["companionSharing"]?.boolValue
        chat.personaId = record["personaId"]?.stringValue
        chat.mirrorId = record["mirrorId"]?.stringValue
        if let interview = record["interview"]?.objectValue {
            chat.interviewId = interview["id"]?.stringValue
            chat.interviewSection = interview["section"]?.stringValue
            chat.interviewItem = interview["item"]?.stringValue
            chat.interviewSectionDone = interview["sectionDone"]?.boolValue
        }
        let sessions = record["sessions"]?.arrayValue ?? []
        if let recorded = sessions.last(where: { $0["recording"]?["ref"]?.stringValue != nil }),
           let ref = recorded["recording"]?["ref"]?.stringValue {
            chat.recordingPath = storageKey(forRef: ref, uid: uid)
            chat.recordingDurationSeconds = recorded["recording"]?["durationSec"]?.doubleValue
        }
        let meta = record["meta"]?.objectValue
        chat.pendingRecordingKey = meta?["pendingRecordingKey"]?.stringValue.map { storageKey(forRef: $0, uid: uid) }
        chat.voiceStatus = meta?["extra"]?["voiceStatus"]?.stringValue
        chat.endedReason = meta?["extra"]?["endedReason"]?.stringValue
        return chat
    }

    // MARK: - Messages

    static func message(_ message: ChatMessage, voice: Bool, sessionId: String?, key: VaultKey) throws -> VaultJSON {
        var object = VaultJSONObject([
            ("id", .string(message.id)), ("author", .string(message.role.rawValue)), ("agentId", .null),
            ("atMs", .int(ms(message.createdAt))),
            ("inputMode", message.voiceSequence != nil || voice ? "voice" : "typed"),
            ("sessionId", message.voiceSequence != nil || voice ? VaultJSON(optional: sessionId) : .null),
            ("voiceSequence", VaultJSON(optional: message.voiceSequence)),
            ("text", try key.seal(message.text, aad: messageTextAAD).json),
        ])
        object["sources"] = .array(try (message.sources ?? []).enumerated().map { index, source in
            [
                "journalId": .string(source.journalId), "type": .string(source.type), "date": .string(source.date),
                "score": .double(source.score),
                "snippet": try key.seal(source.snippet, aad: "messages.sources.\(index).snippet").json,
                "title": try key.seal(source.title, aad: "messages.sources.\(index).title").json,
            ]
        })
        object["modelUsage"] = try message.modelUsage.map {
            try key.seal(String(decoding: try JSONEncoder().encode($0), as: UTF8.self), aad: "messages.modelUsage").json
        } ?? .null
        object["promptDetails"] = try message.promptDetails.map {
            try key.seal(String(decoding: try JSONEncoder().encode($0), as: UTF8.self), aad: "messages.promptDetails").json
        } ?? .null
        object["attachments"] = .array(message.imageRef.map {
            [VaultAttachment(role: "original", kind: "image", ref: $0).json]
        } ?? [])
        if message.promptDetailsExceededStorageLimit == true { object["promptDetailsExceededStorageLimit"] = true }
        return .object(object)
    }

    /// Decode one message. Nil when its text does not decrypt.
    static func chatMessage(_ message: VaultJSON, key: VaultKey) -> ChatMessage? {
        guard let id = message["id"]?.stringValue, let at = message["atMs"]?.safeInt,
              let textField = VaultSealedField(json: message["text"]), let text = try? key.open(textField) else { return nil }
        var sources: [MessageSource] = []
        for source in message["sources"]?.arrayValue ?? [] {
            guard let journalId = source["journalId"]?.stringValue, !journalId.isEmpty,
                  let snippetField = VaultSealedField(json: source["snippet"]),
                  let snippet = try? key.open(snippetField) else { continue }
            sources.append(MessageSource(
                journalId: journalId, snippet: snippet, title: openSafe(key, source["title"]),
                type: source["type"]?.stringValue ?? "", date: source["date"]?.stringValue ?? "",
                score: source["score"]?.doubleValue ?? 0))
        }
        func decoded<T: Decodable>(_ json: VaultJSON?, _ type: T.Type) -> T? {
            guard let field = VaultSealedField(json: json), let plaintext = try? key.open(field) else { return nil }
            return try? JSONDecoder().decode(type, from: Data(plaintext.utf8))
        }
        var result = ChatMessage(
            id: id, role: message["author"]?.stringValue == "user" ? .user : .assistant, text: text, createdAt: date(at),
            sources: sources.isEmpty ? nil : sources, voiceSequence: message["voiceSequence"]?.safeInt,
            modelUsage: decoded(message["modelUsage"], ConversationModelUsage.self),
            promptDetails: decoded(message["promptDetails"], PromptDetails.self))
        result.imageRef = message["attachments"]?.arrayValue?.first(where: { $0["kind"] == "image" })?["ref"]?.stringValue
        result.promptDetailsExceededStorageLimit = message["promptDetailsExceededStorageLimit"]?.boolValue
        return result
    }
}
