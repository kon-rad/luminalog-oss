import Foundation

// Typed read access to the record shapes of version 1, and builders for the
// drafts a writer commits. The record's own JSON stays the source of truth.

struct VaultAttachment: Equatable {
    var role: String
    var kind: String
    /// Root-relative key of the stored object.
    var ref: String
    /// Lowercase hex SHA-256 of the stored (encrypted) object, or nil when not yet verified.
    var sha256: String?
    /// Size of the stored (encrypted) object in bytes, or nil when unknown.
    var bytes: Int?
    var durationSec: Double?
    var width: Int?
    var height: Int?
    var thumbnailRef: String?
    var thumbnailSha256: String?

    init(role: String, kind: String, ref: String, sha256: String? = nil, bytes: Int? = nil,
         durationSec: Double? = nil, width: Int? = nil, height: Int? = nil,
         thumbnailRef: String? = nil, thumbnailSha256: String? = nil) {
        self.role = role
        self.kind = kind
        self.ref = ref
        self.sha256 = sha256
        self.bytes = bytes
        self.durationSec = durationSec
        self.width = width
        self.height = height
        self.thumbnailRef = thumbnailRef
        self.thumbnailSha256 = thumbnailSha256
    }

    init?(json: VaultJSON) {
        guard let ref = json["ref"]?.stringValue else { return nil }
        self.init(
            role: json["role"]?.stringValue ?? "", kind: json["kind"]?.stringValue ?? "", ref: ref,
            sha256: json["sha256"]?.stringValue, bytes: json["bytes"]?.safeInt,
            durationSec: json["durationSec"]?.doubleValue,
            width: json["width"]?.safeInt, height: json["height"]?.safeInt,
            thumbnailRef: json["thumbnailRef"]?.stringValue, thumbnailSha256: json["thumbnailSha256"]?.stringValue
        )
    }

    var json: VaultJSON {
        [
            "role": .string(role), "kind": .string(kind), "ref": .string(ref), "cipher": "LLM1",
            "sha256": VaultJSON(optional: sha256), "bytes": VaultJSON(optional: bytes),
            "durationSec": durationSec.map { .double($0) } ?? .null,
            "width": VaultJSON(optional: width), "height": VaultJSON(optional: height),
            "thumbnailRef": VaultJSON(optional: thumbnailRef), "thumbnailSha256": VaultJSON(optional: thumbnailSha256),
        ]
    }
}

struct VaultItemLink: Equatable {
    static let conflictOf = "conflictOf"
    var rel: String
    var id: String

    var json: VaultJSON { ["rel": .string(rel), "id": .string(id)] }
}

struct VaultMessageSource: Equatable {
    let journalId: String?
    let snippet: VaultSealedField?
    let title: VaultSealedField?
    let json: VaultJSON
}

/// One message of a batch. `json` holds every member, including the ones without a typed accessor.
struct VaultMessage: Equatable {
    let json: VaultJSON

    var id: String { json["id"]?.stringValue ?? "" }
    var author: String { json["author"]?.stringValue ?? "" }
    var agentId: String? { json["agentId"]?.stringValue }
    var atMs: Int { json["atMs"]?.safeInt ?? 0 }
    var inputMode: String? { json["inputMode"]?.stringValue }
    var sessionId: String? { json["sessionId"]?.stringValue }
    var voiceSequence: Int? { json["voiceSequence"]?.safeInt }
    var text: VaultSealedField? { VaultSealedField(json: json["text"]) }
    var modelUsage: VaultSealedField? { VaultSealedField(json: json["modelUsage"]) }
    var promptDetails: VaultSealedField? { VaultSealedField(json: json["promptDetails"]) }
    var attachments: [VaultAttachment] { (json["attachments"]?.arrayValue ?? []).compactMap(VaultAttachment.init(json:)) }
    var sources: [VaultMessageSource] {
        (json["sources"]?.arrayValue ?? []).map {
            VaultMessageSource(
                journalId: $0["journalId"]?.stringValue,
                snippet: VaultSealedField(json: $0["snippet"]),
                title: VaultSealedField(json: $0["title"]),
                json: $0
            )
        }
    }
}

struct VaultConversationSession: Equatable {
    let sessionId: String
    let mode: String?
    let startedAtMs: Int?
    let recordingRef: String?
    let recordingSha256: String?
    let recordingBytes: Int?
}

struct VaultChunk: Equatable {
    let chunkIndex: Int
    let batch: Int
    let firstMessageId: String
    let lastMessageId: String
}

extension VaultJSON {
    init(optional value: String?) { self = value.map { .string($0) } ?? .null }
    init(optional value: Int?) { self = value.map { .int($0) } ?? .null }
}

extension VaultRecord {

    var createdAtMs: Int? { json["createdAtMs"]?.safeInt }
    var updatedAtMs: Int? { json["updatedAtMs"]?.safeInt }
    /// `entryType` of an entry.
    var entryType: String? { json["entryType"]?.stringValue }
    /// `kind` of a conversation, or the subtype of a generic record.
    var kind: String? { json["kind"]?.stringValue }
    var meta: VaultJSONObject? { json["meta"]?.objectValue }

    /// Sealed fields in stored order.
    var fields: [(name: String, field: VaultSealedField)] {
        (json["fields"]?.objectValue?.pairs ?? []).compactMap { pair in
            VaultSealedField(json: pair.value).map { (name: pair.key, field: $0) }
        }
    }

    func field(_ name: String) -> VaultSealedField? {
        VaultSealedField(json: json["fields"]?[name])
    }

    /// Ordered prompts of an entry.
    var prompts: [VaultSealedField] {
        (json["prompts"]?.arrayValue ?? []).compactMap { VaultSealedField(json: $0) }
    }

    /// Ordered sealed lists of a generic record, in stored order.
    var lists: [(name: String, items: [VaultSealedField])] {
        (json["lists"]?.objectValue?.pairs ?? []).map { pair in
            (name: pair.key, items: (pair.value.arrayValue ?? []).compactMap { VaultSealedField(json: $0) })
        }
    }

    var attachments: [VaultAttachment] {
        (json["attachments"]?.arrayValue ?? []).compactMap(VaultAttachment.init(json:))
    }

    var links: [VaultItemLink] {
        (json["links"]?.arrayValue ?? []).compactMap { link in
            guard let rel = link["rel"]?.stringValue, let id = link["id"]?.stringValue else { return nil }
            return VaultItemLink(rel: rel, id: id)
        }
    }

    // Conversation
    var batchCount: Int? { json["batchCount"]?.safeInt }
    var sessions: [VaultConversationSession] {
        (json["sessions"]?.arrayValue ?? []).compactMap { session in
            guard let sessionId = session["sessionId"]?.stringValue else { return nil }
            let recording = session["recording"]
            return VaultConversationSession(
                sessionId: sessionId, mode: session["mode"]?.stringValue, startedAtMs: session["startedAtMs"]?.safeInt,
                recordingRef: recording?["ref"]?.stringValue, recordingSha256: recording?["sha256"]?.stringValue,
                recordingBytes: recording?["bytes"]?.safeInt
            )
        }
    }

    // Messages batch
    var batch: Int? { json["batch"]?.safeInt }
    var messages: [VaultMessage] {
        (json["messages"]?.arrayValue ?? []).map(VaultMessage.init(json:))
    }

    // Chunk map
    var chunks: [VaultChunk] {
        (json["chunks"]?.arrayValue ?? []).compactMap { chunk in
            guard let index = chunk["chunkIndex"]?.safeInt, let batch = chunk["batch"]?.safeInt,
                  let first = chunk["firstMessageId"]?.stringValue, let last = chunk["lastMessageId"]?.stringValue
            else { return nil }
            return VaultChunk(chunkIndex: index, batch: batch, firstMessageId: first, lastMessageId: last)
        }
    }

    // Tombstone
    var deletedAtMs: Int? { json["deletedAtMs"]?.safeInt }
    var releasedRefs: [String] { (json["releasedRefs"]?.arrayValue ?? []).compactMap(\.stringValue) }
}

// MARK: - Draft builders

extension VaultRecordDraft {

    private static func sealedMap(_ fields: [(String, VaultSealedField)]) -> VaultJSON {
        .object(VaultJSONObject(fields.map { ($0.0, $0.1.json) }))
    }

    static func entry(
        id: String, createdAtMs: Int, updatedAtMs: Int, entryType: String,
        fields: [(String, VaultSealedField)], prompts: [VaultSealedField] = [],
        wordCount: Int? = nil, excludeFromShare: Bool = false, meta: VaultJSONObject = VaultJSONObject(),
        attachments: [VaultAttachment] = [], links: [VaultItemLink] = [], undelete: Bool = false
    ) -> VaultRecordDraft {
        var json = VaultJSONObject([
            ("t", .string(VaultRecordType.entry)), ("id", .string(id)),
            ("createdAtMs", .int(createdAtMs)), ("updatedAtMs", .int(updatedAtMs)),
            ("entryType", .string(entryType)), ("wordCount", VaultJSON(optional: wordCount)),
            ("excludeFromShare", .bool(excludeFromShare)),
            ("fields", sealedMap(fields)), ("prompts", .array(prompts.map(\.json))),
            ("meta", .object(meta)), ("attachments", .array(attachments.map(\.json))),
            ("graph", .null), ("links", .array(links.map(\.json))),
        ])
        if undelete { json["undelete"] = true }
        return VaultRecordDraft(json: json)
    }

    static func conversation(
        id: String, createdAtMs: Int, updatedAtMs: Int, kind: String,
        fields: [(String, VaultSealedField)], batchCount: Int, sessions: [VaultJSON] = [], undelete: Bool = false
    ) -> VaultRecordDraft {
        var json = VaultJSONObject([
            ("t", .string(VaultRecordType.conversation)), ("id", .string(id)),
            ("createdAtMs", .int(createdAtMs)), ("updatedAtMs", .int(updatedAtMs)), ("kind", .string(kind)),
            ("fields", sealedMap(fields)),
            ("journalId", .null), ("mirrorId", .null), ("interview", .null), ("localModelId", .null),
            ("sessions", .array(sessions)), ("batchCount", .int(batchCount)),
        ])
        if undelete { json["undelete"] = true }
        return VaultRecordDraft(json: json)
    }

    /// One message in the shape of spec section 9.2, for `messages(conversationId:batch:messages:)`.
    static func message(
        id: String, author: String, atMs: Int, text: VaultSealedField, agentId: String? = nil,
        inputMode: String? = "typed", sessionId: String? = nil
    ) -> VaultJSON {
        [
            "id": .string(id), "author": .string(author), "agentId": VaultJSON(optional: agentId), "atMs": .int(atMs),
            "inputMode": VaultJSON(optional: inputMode), "sessionId": VaultJSON(optional: sessionId),
            "voiceSequence": .null, "text": text.json, "sources": [],
            "modelUsage": .null, "promptDetails": .null, "attachments": [],
        ]
    }

    /// A whole batch: every message it holds, at most 50.
    static func messages(conversationId: String, batch: Int, messages: [VaultJSON]) -> VaultRecordDraft {
        VaultRecordDraft(json: VaultJSONObject([
            ("t", .string(VaultRecordType.messages)),
            ("id", .string(VaultRecord.messagesBatchId(conversationId: conversationId, batch: batch))),
            ("conversationId", .string(conversationId)), ("batch", .int(batch)), ("messages", .array(messages)),
        ]))
    }

    static func chunkMap(conversationId: String, chunkerVersion: Int, chunks: [VaultChunk]) -> VaultRecordDraft {
        VaultRecordDraft(json: VaultJSONObject([
            ("t", .string(VaultRecordType.chunkMap)),
            ("id", .string(VaultRecord.chunkMapId(conversationId: conversationId))),
            ("conversationId", .string(conversationId)), ("chunkerVersion", .int(chunkerVersion)),
            ("chunks", .array(chunks.map {
                ["chunkIndex": .int($0.chunkIndex), "batch": .int($0.batch),
                 "firstMessageId": .string($0.firstMessageId), "lastMessageId": .string($0.lastMessageId)]
            })),
        ]))
    }

    static func tombstone(id: String, itemType: String, deletedAtMs: Int, releasedRefs: [String] = []) -> VaultRecordDraft {
        VaultRecordDraft(json: VaultJSONObject([
            ("t", .string(VaultRecordType.tombstone)), ("id", .string(id)), ("itemType", .string(itemType)),
            ("deletedAtMs", .int(deletedAtMs)), ("releasedRefs", .array(releasedRefs.map { .string($0) })),
        ]))
    }

    /// profile, preferences, report, memory, state or collection.
    static func generic(
        type: String, id: String, createdAtMs: Int, updatedAtMs: Int, kind: String? = nil,
        fields: [(String, VaultSealedField)], lists: [(String, [VaultSealedField])] = [],
        meta: VaultJSONObject = VaultJSONObject(), undelete: Bool = false
    ) -> VaultRecordDraft {
        var json = VaultJSONObject([
            ("t", .string(type)), ("id", .string(id)),
            ("createdAtMs", .int(createdAtMs)), ("updatedAtMs", .int(updatedAtMs)),
        ])
        if let kind { json["kind"] = .string(kind) }
        json["fields"] = sealedMap(fields)
        if !lists.isEmpty {
            json["lists"] = .object(VaultJSONObject(lists.map { ($0.0, .array($0.1.map(\.json))) }))
        }
        json["meta"] = .object(meta)
        if undelete { json["undelete"] = true }
        return VaultRecordDraft(json: json)
    }
}

// MARK: - Views over a resolved state

struct VaultMediaRef: Equatable {
    let ref: String
    let sha256: String?
    let bytes: Int?
    /// The record that names the object.
    let ownerId: String
}

extension VaultState {

    private func newestFirst(_ type: String) -> [VaultRecord] {
        liveRecords.filter { $0.type == type }.sorted { a, b in
            let left = a.createdAtMs ?? 0, right = b.createdAtMs ?? 0
            return left != right ? left > right : VaultState.codeUnitLess(a.id, b.id)
        }
    }

    /// Live entries, newest first: `createdAtMs` descending, then id ascending.
    var entries: [VaultRecord] { newestFirst(VaultRecordType.entry) }

    /// Live conversations, newest first by `createdAtMs`, then id.
    var conversations: [VaultRecord] { newestFirst(VaultRecordType.conversation) }

    /// The messages of one live conversation in stored order: batch number, then position.
    func messages(conversationId: String) -> [VaultMessage] {
        guard let conversation = liveRecord(id: conversationId), conversation.type == VaultRecordType.conversation else {
            return []
        }
        var out: [VaultMessage] = []
        for batch in 0..<(conversation.batchCount ?? 0) {
            let id = VaultRecord.messagesBatchId(conversationId: conversationId, batch: batch)
            if let record = liveRecord(id: id), record.type == VaultRecordType.messages { out += record.messages }
        }
        return out
    }

    /// The chunk map of one live conversation, or nil.
    func chunkMap(conversationId: String) -> VaultRecord? {
        guard let record = liveRecord(id: VaultRecord.chunkMapId(conversationId: conversationId)),
              record.type == VaultRecordType.chunkMap else { return nil }
        return record
    }

    /// Every stored media object one record refers to.
    static func mediaRefs(of record: VaultRecord) -> [VaultMediaRef] {
        var out: [VaultMediaRef] = []
        func add(_ attachments: [VaultAttachment]) {
            for a in attachments {
                out.append(VaultMediaRef(ref: a.ref, sha256: a.sha256, bytes: a.bytes, ownerId: record.id))
                if let thumbnail = a.thumbnailRef, !thumbnail.isEmpty {
                    out.append(VaultMediaRef(ref: thumbnail, sha256: a.thumbnailSha256, bytes: nil, ownerId: record.id))
                }
            }
        }
        switch record.type {
        case VaultRecordType.entry:
            add(record.attachments)
        case VaultRecordType.conversation:
            for session in record.sessions {
                if let ref = session.recordingRef {
                    out.append(VaultMediaRef(ref: ref, sha256: session.recordingSha256, bytes: session.recordingBytes,
                                             ownerId: record.id))
                }
            }
        case VaultRecordType.messages:
            for message in record.messages { add(message.attachments) }
        default:
            break
        }
        return out
    }

    /// Every media object the live records refer to, one per distinct key, sorted by key.
    var mediaRefs: [VaultMediaRef] {
        var seen: [String: VaultMediaRef] = [:]
        for record in liveRecords {
            for media in Self.mediaRefs(of: record) {
                if let held = seen[media.ref], !(held.sha256 == nil && media.sha256 != nil) { continue }
                seen[media.ref] = media
            }
        }
        return seen.values.sorted { VaultState.codeUnitLess($0.ref, $1.ref) }
    }
}
