import Foundation

// What a pending operation holds, and how it is placed on top of a vault head
// that moved since the edit was made.
//
// An operation is a list of mutations. Every value in a mutation is already
// sealed with the data key, so the pending store never holds plaintext. A
// mutation describes the edit (a patch, a deletion, new messages) and not only
// the resulting record, because the record it is finally written as depends on
// what the other devices committed in the meantime:
//
//   (a) item untouched remotely      -> the edit is applied to the head record
//   (b) item deleted remotely        -> a user edit is kept as a new item linked
//                                       "recoveredFrom"; the deletion stands
//   (c) both sides edited the text   -> the remote record keeps the ID, the local
//                                       version becomes a sibling linked "conflictOf"
//   (d) message batches              -> merged by message ID, ordered by time then ID
//
// Planning is pure and repeatable: the same operation on the same head yields
// the same records, including the IDs of siblings, so a retry after a lost
// response writes the same revision again instead of a second one.
//
// The JSON forms here are the ones the web client stores, member for member.

/// A declarative change to one record, applied to whatever the head holds for the item.
struct VaultRecordPatch: Equatable {
    /// Sealed fields to set. `nil` removes the field.
    var fields: [(name: String, value: VaultSealedField?)] = []
    /// Replaces the ordered prompt list of an entry.
    var prompts: [VaultSealedField]?
    /// Replaces named sealed lists of a profile, preferences, report or memory record.
    var lists: [(name: String, items: [VaultSealedField])] = []
    /// Shallow-merged into `meta`.
    var meta = VaultJSONObject()
    /// Top-level plaintext members, for example `wordCount` or `excludeFromShare`.
    var set = VaultJSONObject()
    /// Appended to `meta.editHistory` of an entry.
    var appendEditHistory: (editedAtMs: Int, fields: [String])?
    /// Adds one to `graph.generation` of an entry.
    var bumpGraphGeneration = false
    /// Attachments added to an entry unless one with the same `ref` is present.
    var appendAttachments: [VaultAttachment] = []

    static func == (lhs: VaultRecordPatch, rhs: VaultRecordPatch) -> Bool { lhs.json == rhs.json }

    var json: VaultJSON {
        var object = VaultJSONObject()
        if !fields.isEmpty {
            object["fields"] = .object(VaultJSONObject(fields.map { ($0.name, $0.value?.json ?? .null) }))
        }
        if let prompts { object["prompts"] = .array(prompts.map(\.json)) }
        if !lists.isEmpty {
            object["lists"] = .object(VaultJSONObject(lists.map { ($0.name, .array($0.items.map(\.json))) }))
        }
        if meta.count > 0 { object["meta"] = .object(meta) }
        if set.count > 0 { object["set"] = .object(set) }
        if let edit = appendEditHistory {
            object["appendEditHistory"] = ["editedAtMs": .int(edit.editedAtMs), "fields": .array(edit.fields.map { .string($0) })]
        }
        if bumpGraphGeneration { object["bumpGraphGeneration"] = true }
        if !appendAttachments.isEmpty { object["appendAttachments"] = .array(appendAttachments.map(\.json)) }
        return .object(object)
    }

    init() {}

    init(json: VaultJSON) {
        for pair in json["fields"]?.objectValue?.pairs ?? [] {
            fields.append((pair.key, VaultSealedField(json: pair.value)))
        }
        if let list = json["prompts"]?.arrayValue { prompts = list.compactMap { VaultSealedField(json: $0) } }
        for pair in json["lists"]?.objectValue?.pairs ?? [] {
            lists.append((pair.key, (pair.value.arrayValue ?? []).compactMap { VaultSealedField(json: $0) }))
        }
        meta = json["meta"]?.objectValue ?? VaultJSONObject()
        set = json["set"]?.objectValue ?? VaultJSONObject()
        if let edit = json["appendEditHistory"], let at = edit["editedAtMs"]?.safeInt {
            appendEditHistory = (at, (edit["fields"]?.arrayValue ?? []).compactMap(\.stringValue))
        }
        bumpGraphGeneration = json["bumpGraphGeneration"]?.boolValue ?? false
        appendAttachments = (json["appendAttachments"]?.arrayValue ?? []).compactMap(VaultAttachment.init(json:))
    }

    /// Apply the patch to a record. Members the record has and the patch does not name are kept.
    func applied(to record: VaultJSONObject) -> VaultJSONObject {
        var next = VaultPlanning.strip(record)
        if !fields.isEmpty {
            var object = next["fields"]?.objectValue ?? VaultJSONObject()
            for field in fields { object[field.name] = field.value?.json }
            next["fields"] = .object(object)
        }
        if let prompts { next["prompts"] = .array(prompts.map(\.json)) }
        if !lists.isEmpty {
            var object = next["lists"]?.objectValue ?? VaultJSONObject()
            for list in lists { object[list.name] = .array(list.items.map(\.json)) }
            next["lists"] = .object(object)
        }
        var metaObject = next["meta"]?.objectValue ?? VaultJSONObject()
        var metaChanged = false
        for pair in meta.pairs {
            metaObject[pair.key] = pair.value
            metaChanged = true
        }
        if let edit = appendEditHistory {
            var history = metaObject["editHistory"]?.arrayValue ?? []
            let entry: VaultJSON = ["editedAtMs": .int(edit.editedAtMs), "fields": .array(edit.fields.map { .string($0) })]
            let present = history.contains {
                $0["editedAtMs"]?.safeInt == edit.editedAtMs
                    && ($0["fields"]?.arrayValue ?? []).compactMap(\.stringValue) == edit.fields
            }
            if !present { history.append(entry) }
            metaObject["editHistory"] = .array(history)
            metaChanged = true
        }
        if metaChanged { next["meta"] = .object(metaObject) }
        for pair in set.pairs { next[pair.key] = pair.value }
        if bumpGraphGeneration, let graph = next["graph"]?.objectValue,
           let incarnation = graph["incarnation"]?.stringValue, let generation = graph["generation"]?.safeInt {
            next["graph"] = ["incarnation": .string(incarnation), "generation": .int(generation + 1)]
        }
        if !appendAttachments.isEmpty {
            var list = next["attachments"]?.arrayValue ?? []
            var refs = Set(list.compactMap { $0["ref"]?.stringValue })
            for attachment in appendAttachments where refs.insert(attachment.ref).inserted { list.append(attachment.json) }
            next["attachments"] = .array(list)
        }
        return next
    }
}

enum VaultMutation: Equatable {
    /// Create or change one record.
    case upsert(VaultUpsert)
    /// Delete one item. A conversation takes its message batches and chunk map with it.
    case delete(id: String, itemType: String, deletedAtMs: Int)
    /// Add messages to a conversation. `onlyIfEmpty` writes only when it holds none yet (the opening turn).
    case appendMessages(conversationId: String, messages: [VaultJSON], onlyIfEmpty: Bool)

    var affectedType: String {
        switch self {
        case .upsert(let value): return value.itemType
        case .delete(_, let type, _): return type
        case .appendMessages: return VaultRecordType.conversation
        }
    }

    /// The item the mutation names.
    var itemId: String {
        switch self {
        case .upsert(let upsert): return upsert.id
        case .delete(let id, _, _): return id
        case .appendMessages(let conversationId, _, _): return conversationId
        }
    }

    var json: VaultJSON {
        switch self {
        case .upsert(let u):
            return [
                "kind": "upsert", "id": .string(u.id), "itemType": .string(u.itemType),
                "baseRev": u.baseRev.map { .int($0) } ?? .null, "result": .object(u.result),
                "patch": u.patch?.json ?? .null, "onDivergence": .string(u.onDivergence.rawValue),
                "contentFields": .array(u.contentFields.map { .string($0) }),
                "baseFields": .object(VaultJSONObject(u.baseFields.map { ($0.name, $0.value?.json ?? .null) })),
            ]
        case .delete(let id, let itemType, let deletedAtMs):
            return ["kind": "delete", "id": .string(id), "itemType": .string(itemType), "deletedAtMs": .int(deletedAtMs)]
        case .appendMessages(let conversationId, let messages, let onlyIfEmpty):
            var object = VaultJSONObject([
                ("kind", "appendMessages"), ("conversationId", .string(conversationId)), ("messages", .array(messages)),
            ])
            if onlyIfEmpty { object["onlyIfEmpty"] = true }
            return .object(object)
        }
    }

    init?(json: VaultJSON) {
        switch json["kind"]?.stringValue {
        case "upsert":
            guard let id = json["id"]?.stringValue, let itemType = json["itemType"]?.stringValue,
                  let result = json["result"]?.objectValue else { return nil }
            let patch = json["patch"].flatMap { $0.objectValue == nil ? nil : VaultRecordPatch(json: $0) }
            self = .upsert(VaultUpsert(
                id: id, itemType: itemType, baseRev: json["baseRev"]?.safeInt, result: result, patch: patch,
                onDivergence: VaultUpsert.Divergence(rawValue: json["onDivergence"]?.stringValue ?? "") ?? .overwrite,
                contentFields: (json["contentFields"]?.arrayValue ?? []).compactMap(\.stringValue),
                baseFields: (json["baseFields"]?.objectValue?.pairs ?? []).map { ($0.key, VaultSealedField(json: $0.value)) }))
        case "delete":
            guard let id = json["id"]?.stringValue, let itemType = json["itemType"]?.stringValue,
                  let at = json["deletedAtMs"]?.safeInt else { return nil }
            self = .delete(id: id, itemType: itemType, deletedAtMs: at)
        case "appendMessages":
            guard let conversationId = json["conversationId"]?.stringValue,
                  let messages = json["messages"]?.arrayValue else { return nil }
            self = .appendMessages(
                conversationId: conversationId, messages: messages, onlyIfEmpty: json["onlyIfEmpty"]?.boolValue ?? false)
        default:
            return nil
        }
    }
}

struct VaultUpsert: Equatable {
    enum Divergence: String {
        /// Keep the remote record and write the local version as a sibling.
        case sibling
        /// Apply the edit on top of whatever the head holds.
        case overwrite
    }

    var id: String
    /// The record type (`t`).
    var itemType: String
    /// Revision of the record this edit was made on, or nil when the item did not exist.
    var baseRev: Int?
    /// The whole record as the editing device saw it after the edit. Used for creates, siblings and recovered copies.
    var result: VaultJSONObject
    /// The edit alone. Nil for a create or a whole-record replacement.
    var patch: VaultRecordPatch?
    var onDivergence: Divergence
    /// Field names whose remote change makes the edit divergent (user-written text).
    var contentFields: [String] = []
    /// The sealed value of each content field before the edit, or nil when it was absent.
    var baseFields: [(name: String, value: VaultSealedField?)] = []

    static func == (lhs: VaultUpsert, rhs: VaultUpsert) -> Bool {
        VaultMutation.upsert(lhs).json == VaultMutation.upsert(rhs).json
    }
}

struct VaultConflictNote: Equatable {
    enum Kind: String {
        case sibling, recovered, dropped
    }

    var kind: Kind
    /// The item the edit was aimed at.
    var itemId: String
    var itemType: String
    /// The new item that holds the local version, for `sibling` and `recovered`.
    var newItemId: String?
    /// `both-edited`, `deleted-remotely`, `already-present` or `nothing-to-delete`.
    var reason: String

    var json: VaultJSON {
        var object = VaultJSONObject([("kind", .string(kind.rawValue)), ("itemId", .string(itemId)), ("itemType", .string(itemType))])
        if let newItemId { object["newItemId"] = .string(newItemId) }
        object["reason"] = .string(reason)
        return .object(object)
    }

    init(kind: Kind, itemId: String, itemType: String, newItemId: String? = nil, reason: String) {
        self.kind = kind
        self.itemId = itemId
        self.itemType = itemType
        self.newItemId = newItemId
        self.reason = reason
    }

    init?(json: VaultJSON) {
        guard let kind = Kind(rawValue: json["kind"]?.stringValue ?? ""), let itemId = json["itemId"]?.stringValue else { return nil }
        self.init(kind: kind, itemId: itemId, itemType: json["itemType"]?.stringValue ?? "",
                  newItemId: json["newItemId"]?.stringValue, reason: json["reason"]?.stringValue ?? "")
    }
}

struct VaultRebasePlan: Equatable {
    /// Records to commit. Empty when the head already holds everything the operation wanted.
    var records: [VaultRecordDraft]
    var notes: [VaultConflictNote]
}

enum VaultPlanning {

    /// A record without the members commit owns.
    static func strip(_ record: VaultJSONObject) -> VaultJSONObject {
        var copy = record
        copy["rev"] = nil
        copy["undelete"] = nil
        return copy
    }

    /// Member order does not matter: the same value always gives the same text.
    static func canonical(_ value: VaultJSON) -> String {
        if let object = value.objectValue {
            let keys = object.keys.sorted(by: VaultState.codeUnitLess)
            return "{" + keys.map { VaultJSON.string($0).encodedString() + ":" + canonical(object[$0]!) }.joined(separator: ",") + "}"
        }
        if let array = value.arrayValue { return "[" + array.map(canonical).joined(separator: ",") + "]" }
        return value.encodedString()
    }

    /// Whether a stored record is this draft, ignoring the revision commit assigned.
    static func sameDraft(_ a: VaultJSONObject, _ b: VaultJSONObject) -> Bool {
        var x = a
        var y = b
        x["rev"] = nil
        y["rev"] = nil
        return canonical(.object(x)) == canonical(.object(y))
    }

    static func sameSealed(_ a: VaultSealedField?, _ b: VaultSealedField?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.aad == b.aad && a.envelope.iv == b.envelope.iv && a.envelope.ciphertext == b.envelope.ciphertext
            && a.envelope.tag == b.envelope.tag
    }

    /// A version 4 shaped UUID derived from text: stable for the same input, so a replan repeats it.
    static func derivedUUID(_ input: String) -> String {
        let h = Array(VaultHash.sha256Hex(Data(input.utf8)))
        let nibble = Int(String(h[16]), radix: 16) ?? 0
        let variant = String((nibble & 0x3) | 0x8, radix: 16)
        return String(h[0..<8]) + "-" + String(h[8..<12]) + "-4" + String(h[13..<16]) + "-" + variant
            + String(h[17..<20]) + "-" + String(h[20..<32])
    }

    private static func withLink(_ record: VaultJSONObject, id: String, rel: String, to target: String) -> VaultJSONObject {
        var next = record
        next["id"] = .string(id)
        let links = (next["links"]?.arrayValue ?? []).filter {
            !($0["rel"]?.stringValue == rel && $0["id"]?.stringValue == target)
        }
        next["links"] = .array(links + [VaultItemLink(rel: rel, id: target).json])
        return next
    }

    private static func isBefore(_ a: VaultJSON, _ b: VaultJSON) -> Bool {
        let (x, y) = (a["atMs"]?.safeInt ?? 0, b["atMs"]?.safeInt ?? 0)
        if x != y { return x < y }
        return VaultState.codeUnitLess(a["id"]?.stringValue ?? "", b["id"]?.stringValue ?? "")
    }

    private struct Working {
        /// Head records, overlaid with what this plan already decided.
        var latest: [String: VaultJSONObject]
        var order: [String] = []
        var out: [String: VaultJSONObject] = [:]
        var notes: [VaultConflictNote] = []
        let operationId: String
        let headRevision: Int

        mutating func put(_ record: VaultJSONObject) {
            guard let id = record["id"]?.stringValue else { return }
            if out[id] == nil { order.append(id) }
            out[id] = record
            var held = record
            held["rev"] = .int(headRevision + 1)
            latest[id] = held
        }
    }

    private static func isTombstone(_ record: VaultJSONObject) -> Bool {
        record["t"]?.stringValue == VaultRecordType.tombstone
    }

    private static func planUpsert(_ w: inout Working, _ m: VaultUpsert) {
        let held = w.latest[m.id]
        let userText = m.onDivergence == .sibling && !m.contentFields.isEmpty

        func asNewItem(_ w: inout Working, rel: String, kind: VaultConflictNote.Kind) {
            let newId = derivedUUID("\(w.operationId)|\(m.id)|\(rel)")
            var copy = withLink(strip(m.result), id: newId, rel: rel, to: m.id)
            if copy["t"]?.stringValue == VaultRecordType.entry, copy["graph"]?.objectValue != nil {
                copy["graph"] = [
                    "incarnation": .string(derivedUUID("\(w.operationId)|\(m.id)|\(rel)|graph")), "generation": 1,
                ]
            }
            w.put(copy)
            w.notes.append(VaultConflictNote(
                kind: kind, itemId: m.id, itemType: m.itemType, newItemId: newId,
                reason: kind == .sibling ? "both-edited" : "deleted-remotely"))
        }

        guard let held else {
            w.put(strip(m.result))
            return
        }
        if isTombstone(held) {
            // Never undelete silently. Text the user wrote survives as a new item.
            if userText {
                asNewItem(&w, rel: "recoveredFrom", kind: .recovered)
            } else {
                w.notes.append(VaultConflictNote(kind: .dropped, itemId: m.id, itemType: m.itemType, reason: "deleted-remotely"))
            }
            return
        }
        if held["t"]?.stringValue != m.itemType {
            if userText {
                asNewItem(&w, rel: "conflictOf", kind: .sibling)
            } else {
                w.notes.append(VaultConflictNote(kind: .dropped, itemId: m.id, itemType: m.itemType, reason: "both-edited"))
            }
            return
        }
        let untouched = m.baseRev != nil && (held["rev"]?.safeInt ?? 0) == m.baseRev
        if !untouched && userText {
            let heldFields = held["fields"]?.objectValue
            let resultFields = m.result["fields"]?.objectValue
            let alreadyApplied = m.contentFields.allSatisfy {
                sameSealed(VaultSealedField(json: heldFields?[$0]), VaultSealedField(json: resultFields?[$0]))
            }
            if alreadyApplied && m.patch == nil { return }
            let divergent = !alreadyApplied && m.contentFields.contains { name in
                let base = m.baseFields.first { $0.name == name }?.value
                return !sameSealed(VaultSealedField(json: heldFields?[name]), base)
            }
            if divergent {
                asNewItem(&w, rel: "conflictOf", kind: .sibling)
                return
            }
        }
        w.put(m.patch.map { $0.applied(to: held) } ?? strip(m.result))
    }

    private static func mediaRefs(of record: VaultJSONObject) -> [String] {
        var json = record
        if json["rev"]?.safeInt == nil { json["rev"] = 1 }
        guard let validated = try? VaultRecord(validating: .object(json)) else { return [] }
        return VaultState.mediaRefs(of: validated).map(\.ref)
    }

    private static func planDelete(_ w: inout Working, id: String, itemType: String, deletedAtMs: Int) {
        guard let held = w.latest[id], !isTombstone(held) else {
            w.notes.append(VaultConflictNote(kind: .dropped, itemId: id, itemType: itemType, reason: "nothing-to-delete"))
            return
        }
        func tombstone(_ id: String, _ type: String, _ refs: [String]) -> VaultJSONObject {
            var seen = Set<String>()
            let released = refs.filter { seen.insert($0).inserted && VaultRecord.isValidRef($0) }
            return VaultRecordDraft.tombstone(id: id, itemType: type, deletedAtMs: deletedAtMs, releasedRefs: released).json
        }
        let heldType = held["t"]?.stringValue ?? itemType
        w.put(tombstone(id, heldType, mediaRefs(of: held)))
        if heldType == VaultRecordType.conversation {
            // A deleted conversation takes its message batches and chunk map with it.
            for key in w.latest.keys.sorted(by: VaultState.codeUnitLess) {
                guard let record = w.latest[key], !isTombstone(record),
                      record["conversationId"]?.stringValue == id, let type = record["t"]?.stringValue,
                      type == VaultRecordType.messages || type == VaultRecordType.chunkMap else { continue }
                w.put(tombstone(key, type, []))
            }
        }
    }

    private static func planAppend(_ w: inout Working, conversationId original: String, messages: [VaultJSON], onlyIfEmpty: Bool) {
        if messages.isEmpty { return }
        var conversationId = original
        var conversation: VaultJSONObject
        if let held = w.latest[original], held["t"]?.stringValue == VaultRecordType.conversation {
            conversation = held
        } else {
            // The conversation was deleted on another device (or never reached the
            // vault). The turns are kept in a new conversation; the deletion stands.
            conversationId = derivedUUID("\(w.operationId)|\(original)|recoveredFrom")
            let first = messages.map { $0["atMs"]?.safeInt ?? 0 }.min() ?? 0
            conversation = VaultRecordDraft.conversation(
                id: conversationId, createdAtMs: first, updatedAtMs: first, kind: "text", fields: [], batchCount: 0).json
            conversation["links"] = .array([VaultItemLink(rel: "recoveredFrom", id: original).json])
            w.notes.append(VaultConflictNote(
                kind: .recovered, itemId: original, itemType: VaultRecordType.conversation,
                newItemId: conversationId, reason: "deleted-remotely"))
        }
        let batchCount = conversation["batchCount"]?.safeInt ?? 0
        var batches: [VaultJSONObject] = []
        for batch in 0..<batchCount {
            if let record = w.latest[VaultRecord.messagesBatchId(conversationId: conversationId, batch: batch)],
               record["t"]?.stringValue == VaultRecordType.messages {
                batches.append(record)
            }
        }
        let present = Set(batches.flatMap { ($0["messages"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue } })
        let dropped = VaultConflictNote(kind: .dropped, itemId: original, itemType: VaultRecordType.messages, reason: "already-present")
        if onlyIfEmpty && !present.isEmpty {
            w.notes.append(dropped)
            return
        }
        var seen = present
        let fresh = messages.filter { message in
            guard let id = message["id"]?.stringValue else { return false }
            return seen.insert(id).inserted
        }
        if fresh.isEmpty {
            w.notes.append(dropped)
            return
        }
        // Merge into the open (last) batch by message ID, ordered by time then ID;
        // what does not fit starts new batches.
        let last = batches.last
        let lastMessages = last?["messages"]?.arrayValue ?? []
        let open = last != nil && lastMessages.count < VaultRecord.messagesPerBatch
        var batchNumber = open ? (last?["batch"]?.safeInt ?? batchCount) : batchCount
        var queue = ((open ? lastMessages : []) + fresh).sorted(by: isBefore)
        var newCount = batchCount
        while !queue.isEmpty {
            let chunk = Array(queue.prefix(VaultRecord.messagesPerBatch))
            queue.removeFirst(chunk.count)
            w.put(VaultRecordDraft.messages(conversationId: conversationId, batch: batchNumber, messages: chunk).json)
            newCount = max(newCount, batchNumber + 1)
            batchNumber += 1
        }
        let newest = fresh.map { $0["atMs"]?.safeInt ?? 0 }.max() ?? 0
        var next = strip(conversation)
        next["batchCount"] = .int(newCount)
        next["updatedAtMs"] = .int(max(conversation["updatedAtMs"]?.safeInt ?? 0, newest))
        w.put(next)
    }

    /// Place an operation's mutations on top of `state`, the resolved head of the
    /// vault. Nothing is read or written: the result is the list of records the
    /// next revision should hold.
    static func rebase(state: VaultState, headRevision: Int, operationId: String, mutations: [VaultMutation]) -> VaultRebasePlan {
        var w = Working(latest: state.latest.mapValues(\.json), operationId: operationId, headRevision: headRevision)
        for mutation in mutations {
            switch mutation {
            case .upsert(let upsert): planUpsert(&w, upsert)
            case .delete(let id, let itemType, let deletedAtMs): planDelete(&w, id: id, itemType: itemType, deletedAtMs: deletedAtMs)
            case .appendMessages(let conversationId, let messages, let onlyIfEmpty):
                planAppend(&w, conversationId: conversationId, messages: messages, onlyIfEmpty: onlyIfEmpty)
            }
        }
        return VaultRebasePlan(records: w.order.compactMap { w.out[$0] }.map(VaultRecordDraft.init(json:)), notes: w.notes)
    }
}
