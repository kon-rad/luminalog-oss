import Foundation

/// Names of the record types version 1 defines.
enum VaultRecordType {
    static let entry = "entry"
    static let conversation = "conversation"
    static let messages = "messages"
    static let chunkMap = "chunkmap"
    static let tombstone = "tombstone"
    /// profile, preferences, report, memory, state and collection share one shape.
    static let generic: Set<String> = ["profile", "preferences", "report", "memory", "state", "collection"]
}

/// One validated record from a segment or checkpoint.
///
/// The record keeps the JSON it was read from. Members this version does not
/// know, and whole record types it does not know, are carried through
/// unchanged; only the common rules are applied to them.
struct VaultRecord: Equatable {

    static let messagesPerBatch = 50

    let json: VaultJSONObject
    let type: String
    let id: String
    let rev: Int

    /// Validate one decoded record. Throws `.format` when it breaks a version 1 rule.
    init(validating value: VaultJSON) throws {
        guard let object = value.objectValue else { throw VaultError.format("Record is not an object") }
        guard let id = object["id"]?.stringValue, !id.isEmpty else {
            throw Self.fail(object["id"], "id must be a non-empty string")
        }
        guard let type = object["t"]?.stringValue, !type.isEmpty else { throw Self.fail(id, "t must be a non-empty string") }
        guard let rev = object["rev"]?.safeInt, rev >= 1 else { throw Self.fail(id, "rev must be a positive integer") }
        if let undelete = object["undelete"], undelete != .bool(true) { throw Self.fail(id, "undelete may only be true") }
        try Self.validate(object, type: type, id: id)
        self.json = object
        self.type = type
        self.id = id
        self.rev = rev
    }

    var isTombstone: Bool { type == VaultRecordType.tombstone }
    var undelete: Bool { json["undelete"] == .bool(true) }
    /// Set on `messages` and `chunkmap` records, and on any other record that names a conversation.
    var conversationId: String? { json["conversationId"]?.stringValue }
    /// The type of the item: for a tombstone, the type of the item it deleted.
    var itemType: String { isTombstone ? (json["itemType"]?.stringValue ?? type) : type }

    static func messagesBatchId(conversationId: String, batch: Int) -> String {
        let digits = String(batch)
        return conversationId + "#" + String(repeating: "0", count: max(0, 6 - digits.count)) + digits
    }

    static func chunkMapId(conversationId: String) -> String {
        "chunkmap:" + conversationId
    }

    // MARK: - References

    /// A reference is a root-relative object key. It may not climb out of the
    /// root, and it may not name a vault control object: under `vault/` only
    /// `vault/objects/` is allowed.
    static func isValidRef(_ ref: String) -> Bool {
        if ref.isEmpty || ref.utf16.count > 1024 { return false }
        if ref.hasPrefix("/") || ref.contains("\\") { return false }
        if ref.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F }) { return false }
        for part in ref.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." || part == ".." { return false }
        }
        if ref == "vault" || (ref.hasPrefix("vault/") && !ref.hasPrefix("vault/objects/")) { return false }
        return true
    }

    static func isValidRef(_ json: VaultJSON?) -> Bool {
        guard let ref = json?.stringValue else { return false }
        return isValidRef(ref)
    }

    // MARK: - Validation

    private static func fail(_ id: VaultJSON?, _ why: String) -> VaultError {
        .format("Record \(id?.stringValue ?? "(no id)"): \(why)")
    }

    private static func fail(_ id: String, _ why: String) -> VaultError {
        .format("Record \(id): \(why)")
    }

    private static func isAbsent(_ value: VaultJSON?) -> Bool {
        value == nil || value == .null
    }

    private static func checkSealedMap(_ id: String, _ name: String, _ value: VaultJSON?) throws {
        guard let object = value?.objectValue else { throw fail(id, "\(name) must be an object") }
        for pair in object.pairs where VaultSealedField(json: pair.value) == nil {
            throw fail(id, "\(name).\(pair.key) is not a sealed field")
        }
    }

    private static func checkSealedList(_ id: String, _ value: VaultJSON?, _ why: String) throws {
        guard let list = value?.arrayValue, list.allSatisfy({ VaultSealedField(json: $0) != nil }) else {
            throw fail(id, why)
        }
    }

    private static func checkSealedOrNull(_ id: String, _ name: String, _ value: VaultJSON?) throws {
        if !isAbsent(value), VaultSealedField(json: value) == nil { throw fail(id, "\(name) is not a sealed field") }
    }

    private static func checkHash(_ id: String, _ name: String, _ value: VaultJSON?) throws {
        if !isAbsent(value), !VaultHash.isHex64(value) {
            throw fail(id, "\(name) must be 64 lowercase hex characters or null")
        }
    }

    private static func checkAttachments(_ id: String, _ value: VaultJSON?) throws {
        guard let list = value?.arrayValue else { throw fail(id, "attachments must be an array") }
        for item in list {
            guard let attachment = item.objectValue else { throw fail(id, "attachment must be an object") }
            if !isValidRef(attachment["ref"]) { throw fail(id, "attachment ref is not a valid root-relative key") }
            if attachment["cipher"]?.stringValue != "LLM1" { throw fail(id, "attachment cipher must be LLM1") }
            try checkHash(id, "attachment sha256", attachment["sha256"])
            if !isAbsent(attachment["thumbnailRef"]), !isValidRef(attachment["thumbnailRef"]) {
                throw fail(id, "thumbnailRef is not a valid root-relative key")
            }
            try checkHash(id, "attachment thumbnailSha256", attachment["thumbnailSha256"])
        }
    }

    private static func checkLinks(_ id: String, _ value: VaultJSON?) throws {
        guard let value else { return }
        guard let list = value.arrayValue else { throw fail(id, "links must be an array") }
        for link in list where link["rel"]?.stringValue == nil || link["id"]?.stringValue == nil {
            throw fail(id, "malformed link")
        }
    }

    private static func checkTimestamps(_ id: String, _ object: VaultJSONObject) throws {
        if object["createdAtMs"]?.safeInt == nil || object["updatedAtMs"]?.safeInt == nil {
            throw fail(id, "missing timestamps")
        }
    }

    private static func validate(_ object: VaultJSONObject, type: String, id: String) throws {
        switch type {
        case VaultRecordType.entry:
            try checkTimestamps(id, object)
            if object["entryType"]?.stringValue == nil { throw fail(id, "entryType must be a string") }
            try checkSealedMap(id, "fields", object["fields"])
            try checkSealedList(id, object["prompts"], "prompts must be sealed fields")
            if object["meta"]?.objectValue == nil { throw fail(id, "meta must be an object") }
            try checkAttachments(id, object["attachments"])
            try checkLinks(id, object["links"])
            if object["links"]?.arrayValue == nil { throw fail(id, "links must be an array") }

        case VaultRecordType.conversation:
            try checkTimestamps(id, object)
            if object["kind"]?.stringValue == nil { throw fail(id, "kind must be a string") }
            try checkSealedMap(id, "fields", object["fields"])
            guard let sessions = object["sessions"]?.arrayValue else { throw fail(id, "sessions must be an array") }
            for session in sessions {
                if session["sessionId"]?.stringValue == nil { throw fail(id, "malformed session") }
                let recording = session["recording"]
                if !isAbsent(recording) {
                    if recording?.objectValue == nil || !isValidRef(recording?["ref"])
                        || recording?["cipher"]?.stringValue != "LLM1" {
                        throw fail(id, "malformed recording")
                    }
                    try checkHash(id, "recording sha256", recording?["sha256"])
                }
            }
            guard let batchCount = object["batchCount"]?.safeInt, batchCount >= 0 else {
                throw fail(id, "batchCount must be a non-negative integer")
            }
            try checkLinks(id, object["links"])

        case VaultRecordType.messages:
            guard let conversationId = object["conversationId"]?.stringValue, !conversationId.isEmpty else {
                throw fail(id, "missing conversationId")
            }
            guard let batch = object["batch"]?.safeInt, batch >= 0 else {
                throw fail(id, "batch must be a non-negative integer")
            }
            if id != messagesBatchId(conversationId: conversationId, batch: batch) {
                throw fail(id, "id does not match conversationId and batch")
            }
            guard let messages = object["messages"]?.arrayValue else { throw fail(id, "messages must be an array") }
            if messages.count > messagesPerBatch { throw fail(id, "a batch holds at most \(messagesPerBatch) messages") }
            var seen = Set<String>()
            for message in messages {
                guard message.objectValue != nil, let messageId = message["id"]?.stringValue, !messageId.isEmpty else {
                    throw fail(id, "malformed message")
                }
                if !seen.insert(messageId).inserted { throw fail(id, "duplicate message \(messageId)") }
                if message["author"]?.stringValue == nil { throw fail(id, "message author must be a string") }
                if message["atMs"]?.safeInt == nil { throw fail(id, "message atMs must be an integer") }
                if VaultSealedField(json: message["text"]) == nil { throw fail(id, "message text is not a sealed field") }
                guard let sources = message["sources"]?.arrayValue else {
                    throw fail(id, "message sources must be an array")
                }
                for source in sources {
                    if source.objectValue == nil { throw fail(id, "malformed message source") }
                    try checkSealedOrNull(id, "source snippet", source["snippet"])
                    try checkSealedOrNull(id, "source title", source["title"])
                }
                try checkSealedOrNull(id, "modelUsage", message["modelUsage"])
                try checkSealedOrNull(id, "promptDetails", message["promptDetails"])
                try checkAttachments(id, message["attachments"])
            }

        case VaultRecordType.chunkMap:
            guard let conversationId = object["conversationId"]?.stringValue, !conversationId.isEmpty else {
                throw fail(id, "missing conversationId")
            }
            if id != chunkMapId(conversationId: conversationId) { throw fail(id, "id does not match conversationId") }
            if object["chunkerVersion"]?.safeInt == nil { throw fail(id, "chunkerVersion must be an integer") }
            guard let chunks = object["chunks"]?.arrayValue else { throw fail(id, "chunks must be an array") }
            for chunk in chunks {
                if chunk.objectValue == nil || chunk["chunkIndex"]?.safeInt == nil || chunk["batch"]?.safeInt == nil
                    || chunk["firstMessageId"]?.stringValue == nil || chunk["lastMessageId"]?.stringValue == nil {
                    throw fail(id, "malformed chunk")
                }
            }

        case VaultRecordType.tombstone:
            guard let itemType = object["itemType"]?.stringValue, !itemType.isEmpty else {
                throw fail(id, "missing itemType")
            }
            if itemType == VaultRecordType.tombstone { throw fail(id, "a tombstone cannot delete a tombstone") }
            if object["deletedAtMs"]?.safeInt == nil { throw fail(id, "deletedAtMs must be an integer") }
            guard let refs = object["releasedRefs"]?.arrayValue, refs.allSatisfy({ isValidRef($0) }) else {
                throw fail(id, "releasedRefs must be valid root-relative keys")
            }
            if object["undelete"] != nil { throw fail(id, "a tombstone cannot carry undelete") }

        case _ where VaultRecordType.generic.contains(type):
            try checkTimestamps(id, object)
            try checkSealedMap(id, "fields", object["fields"])
            if let lists = object["lists"] {
                guard let listsObject = lists.objectValue else { throw fail(id, "lists must be an object") }
                for pair in listsObject.pairs {
                    try checkSealedList(id, pair.value, "lists.\(pair.key) must be sealed fields")
                }
            }
            if object["meta"]?.objectValue == nil { throw fail(id, "meta must be an object") }
            try checkLinks(id, object["links"])

        default:
            break
        }
    }
}

/// A record before commit assigns its revision: the same JSON without a trusted `rev`.
struct VaultRecordDraft: Equatable {
    var json: VaultJSONObject

    init(json: VaultJSONObject) {
        self.json = json
    }

    /// A draft that rewrites an existing record, keeping every member it has.
    init(rewriting record: VaultRecord) {
        self.json = record.json
    }

    var id: String? { json["id"]?.stringValue }
}
