import FirebaseFirestore
import Foundation
import CoreFoundation

/// Only confirmed, positive, JavaScript-safe integer generations and lowercase
/// UUID incarnations are usable.
enum GraphEvidenceGeneration {
    private static func positiveSafeInteger(_ raw: Any?) throws -> Int64 {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)),
              let value = Int64(exactly: number), value > 0, value <= 9_007_199_254_740_991 else {
            throw GraphEvidenceError.unavailable
        }
        return value
    }

    static func required(_ data: [String: Any]) throws -> Int64 {
        try positiveSafeInteger(data["graphSourceGeneration"])
    }

    static func requiredIncarnation(_ data: [String: Any]) throws -> String {
        guard let value = data["graphSourceIncarnation"] as? String,
              GraphSourceRegistry.isValidIncarnation(value) else {
            throw GraphEvidenceError.unavailable
        }
        return value
    }

    static func requireSame(_ first: [String: Any], _ second: [String: Any]) throws -> Int64 {
        let before = try required(first), after = try required(second)
        let beforeIncarnation = try requiredIncarnation(first)
        let afterIncarnation = try requiredIncarnation(second)
        guard before == after, beforeIncarnation == afterIncarnation else {
            throw GraphEvidenceError.sourceChanged
        }
        return before
    }

    static func validateRegistry(_ data: [String: Any], expectedIncarnation: String, expectedGeneration: Int64) throws {
        guard Set(data.keys) == Set(["incarnation", "generation", "deleted"]),
              let deleted = data["deleted"] as? Bool,
              let incarnation = data["incarnation"] as? String,
              GraphSourceRegistry.isValidIncarnation(incarnation) else {
            throw GraphEvidenceError.unavailable
        }
        let generation = try positiveSafeInteger(data["generation"])
        guard !deleted, incarnation == expectedIncarnation, generation == expectedGeneration else {
            throw GraphEvidenceError.sourceChanged
        }
    }
}

/// Pure, strict conversion of authoritative Firestore source data. Assistant
/// messages and speaker-unknown raw transcripts are never user evidence.
enum GraphEvidenceDecoding {
    static func journal(sourceID: String, documentID: String, data: [String: Any],
                        ownerID: String, cipher: FieldCipher) throws -> GraphEvidenceSource {
        let generation = try GraphEvidenceGeneration.required(data)
        _ = try GraphEvidenceGeneration.requiredIncarnation(data)
        let reference = try GraphEvidenceReference(sourceID)
        guard reference.kind == .journal, reference.documentID == documentID else { throw GraphEvidenceError.invalidSource }
        guard data["userId"] as? String == ownerID,
              let type = data["type"] as? String, JournalType(rawValue: type) == .text else {
            throw GraphEvidenceError.invalidEvidence
        }
        // A text label alone does not prove that content was entered by the
        // owner if the record also carries media or transcription metadata.
        guard data["transcriptStatus"] == nil, data["handwritingTranscription"] == nil else {
            throw GraphEvidenceError.invalidEvidence
        }
        if let rawMedia = data["media"] {
            guard let media = rawMedia as? [Any], media.isEmpty else { throw GraphEvidenceError.invalidEvidence }
        }
        for key in ["processingStatus"] {
            if let raw = data[key] {
                guard let status = raw as? String, status == "ready" else { throw GraphEvidenceError.unavailable }
            }
        }
        let text = try cipher.opened(data["content"], "journals.content")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw GraphEvidenceError.invalidEvidence }
        let timestamp = (data["createdAt"] as? Timestamp).map {
            GraphEvidenceTimestamp(seconds: $0.seconds, nanoseconds: $0.nanoseconds)
        }
        return try GraphEvidenceSource.make(sourceID: sourceID, passages: [.init(id: "body", text: text,
            recordedAt: timestamp?.date, recordedTimestamp: timestamp)], generation: generation)
    }

    static func chat(sourceID: String, reference: GraphEvidenceReference, data: [String: Any],
                     messages: [(id: String, data: [String: Any])], ownerID: String,
                     cipher: FieldCipher, now: Date = Date()) throws -> GraphEvidenceSource {
        let generation = try GraphEvidenceGeneration.required(data)
        _ = try GraphEvidenceGeneration.requiredIncarnation(data)
        let canonical = try GraphEvidenceReference(sourceID)
        guard canonical.kind == reference.kind, canonical.documentID == reference.documentID else {
            throw GraphEvidenceError.invalidSource
        }
        guard data["userId"] as? String == ownerID,
              let rawKind = data["kind"] as? String, let kind = ChatKind(rawValue: rawKind) else {
            throw GraphEvidenceError.invalidEvidence
        }
        let interview: Bool
        if let raw = data["interviewId"] {
            guard let id = raw as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw GraphEvidenceError.invalidEvidence
            }
            interview = true
        } else {
            interview = false
        }
        let settledThrough: Timestamp
        switch reference.kind {
        case .chat:
            guard kind == .text, !interview else { throw GraphEvidenceError.invalidSource }
            guard let lastMessage = data["lastMessageAt"] as? Timestamp,
                  now.timeIntervalSince(lastMessage.dateValue()) >= UserFactPlanner.textChatSettleInterval else {
                throw GraphEvidenceError.unavailable
            }
            settledThrough = lastMessage
        case .call:
            guard kind == .voice, !interview else { throw GraphEvidenceError.invalidSource }
            // Legacy clients can still mutate a completed call's messages
            // without a parent revision. An endedReason cannot prove that the
            // server transcript is complete or immutable.
            throw GraphEvidenceError.unavailable
        case .lifeStory:
            guard kind == .voice, interview else { throw GraphEvidenceError.invalidSource }
            throw GraphEvidenceError.unavailable
        case .journal: throw GraphEvidenceError.invalidSource
        }
        guard messages.count <= 4_096 else { throw GraphEvidenceError.sourceTooLarge }
        guard Set(messages.map(\.id)).count == messages.count else { throw GraphEvidenceError.invalidEvidence }
        var turns: [(seconds: Int64, nanos: Int32, passage: GraphEvidencePassage)] = []
        for message in messages {
            guard !message.id.isEmpty,
                  let role = (message.data["role"] as? String).flatMap(MessageRole.init(rawValue:)),
                  let created = message.data["createdAt"] as? Timestamp else {
                throw GraphEvidenceError.invalidEvidence
            }
            // Check every role: a newer assistant turn also means the parent
            // watermark is stale or the conversation is not yet settled.
            let afterParent = created.seconds > settledThrough.seconds ||
                (created.seconds == settledThrough.seconds && created.nanoseconds > settledThrough.nanoseconds)
            guard !afterParent,
                  now.timeIntervalSince(created.dateValue()) >= UserFactPlanner.textChatSettleInterval else {
                throw GraphEvidenceError.unavailable
            }
            guard role == .user else { continue }
            let text = try cipher.opened(message.data["text"], "messages.text")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let timestamp = GraphEvidenceTimestamp(seconds: created.seconds, nanoseconds: created.nanoseconds)
            turns.append((created.seconds, created.nanoseconds, .init(id: message.id, text: text,
                recordedAt: timestamp.date, recordedTimestamp: timestamp)))
        }
        turns.sort {
            if $0.seconds != $1.seconds { return $0.seconds < $1.seconds }
            if $0.nanos != $1.nanos { return $0.nanos < $1.nanos }
            return $0.passage.id < $1.passage.id
        }
        return try GraphEvidenceSource.make(sourceID: sourceID, passages: turns.map(\.passage), generation: generation)
    }
}

/// Resolves citations through Firestore's current owner-scoped server data.
/// The caller must invalidate visible graph state on source/auth changes and
/// revalidate immediately before use; two reads detect ordinary races but do
/// not lock Firebase's private state against later changes.
@MainActor
final class GraphEvidenceReader {
    private let auth: AuthService
    private let keys: UserKeyStore
    private let firestore: Firestore
    private let accountID: String
    private let generation: UUID

    init(auth: AuthService, keys: UserKeyStore, accountID: String, firestore: Firestore = .firestore()) throws {
        guard auth.currentUserId == accountID, keys.ownerID == accountID, keys.currentCipher != nil else {
            throw GraphEvidenceError.unavailable
        }
        self.auth = auth
        self.keys = keys
        self.firestore = firestore
        self.accountID = accountID
        self.generation = keys.generation
    }

    /// Two complete server reads catch ordinary edits/deletions during the
    /// first read. Matching both incarnation and generation prevents a
    /// delete/recreate with the same ID from matching old evidence.
    func readCurrent(sourceID: String) async throws -> GraphEvidenceSource {
        let reference = try GraphEvidenceReference(sourceID)
        let first = try await read(sourceID: sourceID, reference: reference)
        let second = try await read(sourceID: sourceID, reference: reference)
        try checkAccount()
        guard first.incarnation == second.incarnation else { throw GraphEvidenceError.sourceChanged }
        return try GraphEvidenceSource.matching(first.source, second.source, sourceID: sourceID)
    }

    func resolve(sourceID: String, expectedDigest: String, excerpt: String) async throws -> GraphEvidenceSource {
        guard expectedDigest.utf8.count == 64,
              expectedDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw GraphEvidenceError.invalidEvidence
        }
        let source = try await readCurrent(sourceID: sourceID)
        try checkAccount()
        guard source.digest == expectedDigest else { throw GraphEvidenceError.sourceChanged }
        guard source.containsUserExcerpt(excerpt) else { throw GraphEvidenceError.invalidEvidence }
        return source
    }

    private func checkAccount() throws {
        guard auth.currentUserId == accountID, keys.ownerID == accountID,
              keys.generation == generation, keys.currentCipher != nil else {
            throw GraphEvidenceError.accountChanged
        }
    }

    private func read(sourceID: String, reference: GraphEvidenceReference) async throws -> (source: GraphEvidenceSource, incarnation: String) {
        try checkAccount()
        if reference.kind == .journal {
            let document = try await firestore.collection("journals").document(reference.documentID).getDocument(source: .server)
            try checkAccount()
            guard !document.metadata.isFromCache, !document.metadata.hasPendingWrites else { throw GraphEvidenceError.unavailable }
            guard let data = document.data() else { throw GraphEvidenceError.missingSource }
            let generation = try GraphEvidenceGeneration.required(data)
            let incarnation = try GraphEvidenceGeneration.requiredIncarnation(data)
            let registry = try await GraphSourceRegistry.journalDocument(db: firestore, uid: accountID, journalId: reference.documentID)
                .getDocument(source: .server)
            try checkAccount()
            guard !registry.metadata.isFromCache, !registry.metadata.hasPendingWrites else { throw GraphEvidenceError.unavailable }
            guard let registryData = registry.data() else { throw GraphEvidenceError.unavailable }
            try GraphEvidenceGeneration.validateRegistry(registryData, expectedIncarnation: incarnation, expectedGeneration: generation)
            guard let cipher = keys.currentCipher else { throw GraphEvidenceError.accountChanged }
            let source = try GraphEvidenceDecoding.journal(sourceID: sourceID, documentID: reference.documentID,
                                                           data: data, ownerID: accountID, cipher: cipher)
            return (source, incarnation)
        }
        let parent = firestore.collection("chats").document(reference.documentID)
        let chat = try await parent.getDocument(source: .server)
        try checkAccount()
        guard !chat.metadata.isFromCache, !chat.metadata.hasPendingWrites else { throw GraphEvidenceError.unavailable }
        guard let data = chat.data(), data["userId"] as? String == accountID else { throw GraphEvidenceError.missingSource }
        let messages = try await parent.collection("messages").limit(to: 4_097).getDocuments(source: .server)
        try checkAccount()
        guard !messages.metadata.isFromCache, !messages.metadata.hasPendingWrites else { throw GraphEvidenceError.unavailable }
        guard messages.documents.count <= 4_096 else { throw GraphEvidenceError.sourceTooLarge }
        let after = try await parent.getDocument(source: .server)
        try checkAccount()
        guard !after.metadata.isFromCache, !after.metadata.hasPendingWrites,
              let afterData = after.data(), afterData["userId"] as? String == accountID else {
            throw GraphEvidenceError.unavailable
        }
        let generation = try GraphEvidenceGeneration.requireSame(data, afterData)
        let incarnation = try GraphEvidenceGeneration.requiredIncarnation(afterData)
        let registry = try await GraphSourceRegistry.chatDocument(db: firestore, uid: accountID, chatId: reference.documentID)
            .getDocument(source: .server)
        try checkAccount()
        guard !registry.metadata.isFromCache, !registry.metadata.hasPendingWrites else { throw GraphEvidenceError.unavailable }
        guard let registryData = registry.data() else { throw GraphEvidenceError.unavailable }
        try GraphEvidenceGeneration.validateRegistry(registryData, expectedIncarnation: incarnation, expectedGeneration: generation)
        guard let cipher = keys.currentCipher else { throw GraphEvidenceError.accountChanged }
        let source = try GraphEvidenceDecoding.chat(sourceID: sourceID, reference: reference, data: data,
            messages: messages.documents.map { (id: $0.documentID, data: $0.data()) }, ownerID: accountID, cipher: cipher)
        return (source, incarnation)
    }
}
