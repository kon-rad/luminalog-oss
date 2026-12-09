import Foundation

/// Persona memory uses the same extraction prompt as journal memory, but its own store.
@MainActor
final class PersonaMemoryService {
    private let store: PersonaMemoryStoring
    private let extractor: UserFactExtracting
    private let auth: AuthService
    private let keys: UserKeyStore
    private let consent: () -> Bool
    private let sharingEnabled: (String, String) -> Bool
    private var active = Set<String>()
    private var deletingSources = Set<String>()
    private var sourceVersions: [String: Int] = [:]

    init(store: PersonaMemoryStoring, extractor: UserFactExtracting, auth: AuthService, keys: UserKeyStore, consent: @escaping () -> Bool, sharingEnabled: @escaping (String, String) -> Bool = { uid, persona in PersonaSharingStore().sharing(for: persona, accountID: uid).pastConversations }) {
        self.store = store; self.extractor = extractor; self.auth = auth; self.keys = keys; self.consent = consent; self.sharingEnabled = sharingEnabled
    }

    func extract(chat: Chat, messages: [ChatMessage]) async throws {
        guard !deletingSources.contains(chat.id), let persona = chat.persona, sharingEnabled(chat.userId, persona.personaId), chat.localModelID == nil, consent(), auth.currentUserId == chat.userId,
              keys.ownerID == chat.userId, keys.currentCipher != nil,
              let episode = UserFactPlanner.episode(from: chat, messages: messages, requireSettled: false) else { return }
        let key = chat.userId + "|" + persona.personaId
        guard active.insert(key).inserted else { return }
        defer { active.remove(key) }
        let generation = keys.generation
        let sourceVersion = sourceVersions[chat.id, default: 0]
        func validate() throws {
            guard consent(), sharingEnabled(chat.userId, persona.personaId),
                  auth.currentUserId == chat.userId, keys.ownerID == chat.userId,
                  keys.generation == generation, keys.currentCipher != nil,
                  sourceVersions[chat.id, default: 0] == sourceVersion else { throw PersonaMemoryError.accountChanged }
        }
        var progress = try await store.progress(accountID: chat.userId, personaID: persona.personaId)
        try validate()
        guard progress[chat.id] != episode.stamp else { return }
        let existing = try await store.all(accountID: chat.userId, personaID: persona.personaId)
        try validate()
        let batch = UserFactPlanner.singleEpisodeBatch(episode: episode, facts: [], now: Date(), timeZone: .current)
        let current = existing.filter { !$0.isDeleted }
        let known = current.enumerated().map { index, memory in
            KnownFactInput(ref: "f\(index + 1)", category: memory.category, subject: memory.subject,
                           statement: memory.statement, since: nil, userAuthored: memory.userAuthored)
        }
        let rejected = existing.filter { $0.isDeleted }.map { RejectedFactInput(category: $0.category, statement: $0.statement) }
        var request = UserFactsRequest(entries: batch.request.entries, facts: known, rejected: rejected)
        request.personaId = persona.personaId
        let result = try await extractor.extractUserFacts(request)
        try validate()
        let fresh = try await store.all(accountID: chat.userId, personaID: persona.personaId)
        try validate()
        guard fresh.sorted(by: { $0.id < $1.id }) == existing.sorted(by: { $0.id < $1.id }) else {
            throw PersonaMemoryError.accountChanged
        }
        var statements = Set(existing.map { $0.statement.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) })
        for operation in result.ops where operation.evidence.contains(episode.id) {
            try validate()
            if operation.op == "add" {
                guard let statement = operation.statement?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !statement.isEmpty, statement.count <= 500,
                      let category = operation.category.flatMap(UserFactCategory.decodeMigrating),
                      statements.insert(statement.lowercased()).inserted else { continue }
                var memory = PersonaMemory(id: UUID().uuidString, statement: statement, sourceChatID: chat.id, createdAt: Date())
                memory.sourceChatIDs = [chat.id]
                memory.category = category.rawValue
                memory.importance = min(10, max(1, operation.importance ?? 5))
                memory.subject = operation.subject ?? ""
                try await store.save(memory, accountID: chat.userId, personaID: persona.personaId)
            } else if let ref = operation.ref, ref.hasPrefix("f"), let index = Int(ref.dropFirst()),
                      index > 0, index <= current.count {
                var memory = current[index - 1]
                var sources = memory.sourceChatIDs ?? [memory.sourceChatID]
                if !sources.contains(chat.id) { sources.append(chat.id) }
                memory.sourceChatIDs = sources
                if operation.op == "confirm" {
                    try await store.save(memory, accountID: chat.userId, personaID: persona.personaId)
                    continue
                }
                guard !memory.userAuthored else { continue }
                if operation.op == "update", let statement = operation.statement?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !statement.isEmpty, statement.count <= 500 {
                    memory.statement = statement
                    try await store.save(memory, accountID: chat.userId, personaID: persona.personaId)
                } else if operation.op == "invalidate" {
                    try await store.delete(memoryID: memory.id, accountID: chat.userId, personaID: persona.personaId)
                }
            }
        }
        try validate()
        progress[chat.id] = episode.stamp
        try await store.saveProgress(progress, accountID: chat.userId, personaID: persona.personaId)
    }

    func removeSource(chat: Chat) async throws {
        guard let persona = chat.persona else { return }
        deletingSources.insert(chat.id)
        defer { deletingSources.remove(chat.id) }
        sourceVersions[chat.id, default: 0] += 1
        let key = chat.userId + "|" + persona.personaId
        while active.contains(key) { try await Task.sleep(nanoseconds: 100_000_000) }
        active.insert(key)
        defer { active.remove(key) }
        let memories = try await store.all(accountID: chat.userId, personaID: persona.personaId)
        for var memory in memories {
            // Keep rejected memories as encrypted tombstones, as the journal memory flow does.
            if memory.isDeleted { continue }
            let sources = memory.sourceChatIDs ?? [memory.sourceChatID]
            guard sources.contains(chat.id) else { continue }
            let remaining = sources.filter { $0 != chat.id }
            if let first = remaining.first {
                memory.sourceChatID = first
                memory.sourceChatIDs = remaining
                try await store.save(memory, accountID: chat.userId, personaID: persona.personaId)
            } else {
                try await store.delete(memoryID: memory.id, accountID: chat.userId, personaID: persona.personaId)
            }
        }
        var progress = try await store.progress(accountID: chat.userId, personaID: persona.personaId)
        progress.removeValue(forKey: chat.id)
        try await store.saveProgress(progress, accountID: chat.userId, personaID: persona.personaId)
    }

    func reconcile(chats: ChatRepository) async {
        guard let account = auth.currentUserId, keys.ownerID == account, consent() else { return }
        guard let result = try? await chats.fetchPersonaChatsWithSource() else { return }
        for chat in result.chats where chat.userId == account && chat.persona != nil {
            guard auth.currentUserId == account, consent() else { return }
            let age = Date().timeIntervalSince(chat.lastMessageAt)
            guard (chat.kind == .voice && (chat.endedReason != nil || age >= UserFactPlanner.callSettleInterval)) ||
                  (chat.kind == .text && age >= UserFactPlanner.textChatSettleInterval) else { continue }
            guard let messages = try? await chats.fetchMessages(chatId: chat.id) else { continue }
            try? await extract(chat: chat, messages: messages)
        }
    }

    func memories(accountID: String, personaID: String) async throws -> [PersonaMemory] {
        try await store.all(accountID: accountID, personaID: personaID).filter { !$0.isDeleted }.sorted { $0.createdAt > $1.createdAt }
    }

    func save(memory: PersonaMemory, accountID: String, personaID: String) async throws {
        let key = accountID + "|" + personaID
        while active.contains(key) { try await Task.sleep(nanoseconds: 100_000_000) }
        active.insert(key)
        defer { active.remove(key) }
        var edited = memory
        edited.userAuthored = true
        try await store.save(edited, accountID: accountID, personaID: personaID)
    }

    func delete(memory: PersonaMemory, accountID: String, personaID: String) async throws {
        let key = accountID + "|" + personaID
        while active.contains(key) { try await Task.sleep(nanoseconds: 100_000_000) }
        active.insert(key)
        defer { active.remove(key) }
        var deleted = memory
        deleted.isDeleted = true
        deleted.userAuthored = true
        try await store.save(deleted, accountID: accountID, personaID: personaID)
    }

    func context(accountID: String, personaID: String, query: String? = nil) async throws -> String? {
        guard consent(), sharingEnabled(accountID, personaID), auth.currentUserId == accountID else { return nil }
        let memories = try await store.all(accountID: accountID, personaID: personaID)
        let terms = Set(EntryRetriever.tokenize(query ?? ""))
        let ranked = memories.filter { !$0.isDeleted }.sorted { a, b in
            let aMatches = terms.intersection(EntryRetriever.tokenize(a.subject + " " + a.statement)).count
            let bMatches = terms.intersection(EntryRetriever.tokenize(b.subject + " " + b.statement)).count
            if aMatches != bMatches { return aMatches > bMatches }
            if a.importance != b.importance { return a.importance > b.importance }
            return a.createdAt > b.createdAt
        }
        let lines = ranked.prefix(3).map { "- " + $0.statement }
        return lines.isEmpty ? nil : "What this persona remembers from earlier conversations:\n" + lines.joined(separator: "\n")
    }
}
