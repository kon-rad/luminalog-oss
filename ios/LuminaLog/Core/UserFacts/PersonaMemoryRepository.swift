import FirebaseFirestore
import Foundation

/// A memory belongs to one account and one persona; its content is never written in plaintext.
struct PersonaMemory: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var statement: String
    var sourceChatID: String
    var sourceChatIDs: [String]? = nil
    var createdAt: Date
    var category: String = "identity"
    var subject: String = ""
    var userAuthored: Bool = false
    var isDeleted: Bool = false
    var isInvalidated: Bool = false
    var importance: Int = 5
}

enum PersonaMemoryError: Error {
    case unavailable, accountChanged, invalidIdentifier, invalidRecord
}

@MainActor
protocol PersonaMemoryStoring {
    func all(accountID: String, personaID: String) async throws -> [PersonaMemory]
    func allForDeletion(accountID: String, personaID: String) async throws -> [PersonaMemory]
    func save(_ memory: PersonaMemory, accountID: String, personaID: String) async throws
    func saveExtracted(_ memory: PersonaMemory, sourceChatID: String, accountID: String, personaID: String) async throws
    func delete(memoryID: String, accountID: String, personaID: String) async throws
    func removeSource(from memory: PersonaMemory, chatID: String, accountID: String, personaID: String) async throws
    func progress(accountID: String, personaID: String) async throws -> [String: Int64]
    func saveProgress(_ progress: [String: Int64], accountID: String, personaID: String) async throws
}

extension PersonaMemoryStoring {
    func allForDeletion(accountID: String, personaID: String) async throws -> [PersonaMemory] {
        try await all(accountID: accountID, personaID: personaID)
    }
    func removeSource(from memory: PersonaMemory, chatID: String, accountID: String, personaID: String) async throws {
        var updated = memory
        let remaining = (memory.sourceChatIDs ?? [memory.sourceChatID]).filter { $0 != chatID }
        if let first = remaining.first {
            updated.sourceChatID = first
            updated.sourceChatIDs = remaining
            try await save(updated, accountID: accountID, personaID: personaID)
        } else {
            try await delete(memoryID: memory.id, accountID: accountID, personaID: personaID)
        }
    }
}

/// Seals each complete payload and authenticates its account, persona and record identity.
@MainActor
final class PersonaMemoryRepository: PersonaMemoryStoring {
    private let auth: AuthService
    private let keys: UserKeyStore
    private let db: Firestore

    init(auth: AuthService, keys: UserKeyStore, db: Firestore = .firestore()) {
        self.auth = auth
        self.keys = keys
        self.db = db
    }

    private func check(_ uid: String, generation: UUID) throws {
        guard auth.currentUserId == uid, keys.ownerID == uid,
              keys.generation == generation, keys.currentCipher != nil else {
            throw PersonaMemoryError.accountChanged
        }
    }

    private static func valid(_ value: String) -> Bool {
        !value.isEmpty && !value.contains("/") && value != "." && value != ".."
    }

    static func context(uid: String, personaID: String, memoryID: String) throws -> String {
        guard valid(uid), valid(personaID), valid(memoryID) else { throw PersonaMemoryError.invalidIdentifier }
        let data = try JSONEncoder().encode(["personaMemories.v1", uid, personaID, memoryID])
        guard let result = String(data: data, encoding: .utf8) else { throw PersonaMemoryError.invalidRecord }
        return result
    }

    static func progressContext(uid: String, personaID: String) throws -> String {
        guard valid(uid), valid(personaID) else { throw PersonaMemoryError.invalidIdentifier }
        let data = try JSONEncoder().encode(["personaMemoryState.v1", uid, personaID])
        guard let result = String(data: data, encoding: .utf8) else { throw PersonaMemoryError.invalidRecord }
        return result
    }

    private func collection(_ uid: String, _ personaID: String) -> CollectionReference {
        db.collection("personaMemories").document(uid).collection("personas").document(personaID).collection("memories")
    }

    func all(accountID: String, personaID: String) async throws -> [PersonaMemory] {
        try await load(accountID: accountID, personaID: personaID, requireServer: false)
    }

    func allForDeletion(accountID: String, personaID: String) async throws -> [PersonaMemory] {
        try await load(accountID: accountID, personaID: personaID, requireServer: true)
    }

    private func load(accountID: String, personaID: String, requireServer: Bool) async throws -> [PersonaMemory] {
        guard auth.currentUserId == accountID, keys.ownerID == accountID, let cipher = keys.currentCipher else {
            throw PersonaMemoryError.unavailable
        }
        _ = try Self.context(uid: accountID, personaID: personaID, memoryID: "validate")
        let generation = keys.generation
        let snapshot: QuerySnapshot
        if requireServer {
            snapshot = try await collection(accountID, personaID).getDocuments(source: .server)
        } else {
            snapshot = try await collection(accountID, personaID).getDocuments()
        }
        try check(accountID, generation: generation)
        return try snapshot.documents.map { document in
            guard let field = EncryptedField(data: document.data()["payload"]) else { throw PersonaMemoryError.invalidRecord }
            let plaintext = try cipher.decrypt(field, context: Self.context(uid: accountID, personaID: personaID, memoryID: document.documentID))
            guard let data = plaintext.data(using: .utf8) else { throw PersonaMemoryError.invalidRecord }
            let memory = try JSONDecoder().decode(PersonaMemory.self, from: data)
            guard memory.id == document.documentID else { throw PersonaMemoryError.invalidRecord }
            return memory
        }
    }

    func save(_ memory: PersonaMemory, accountID: String, personaID: String) async throws {
        guard auth.currentUserId == accountID, keys.ownerID == accountID, let cipher = keys.currentCipher else {
            throw PersonaMemoryError.unavailable
        }
        let generation = keys.generation
        let context = try Self.context(uid: accountID, personaID: personaID, memoryID: memory.id)
        let data = try JSONEncoder().encode(memory)
        guard let plaintext = String(data: data, encoding: .utf8) else { throw PersonaMemoryError.invalidRecord }
        let payload = try cipher.encrypt(plaintext, context: context).firestoreData
        try check(accountID, generation: generation)
        try await collection(accountID, personaID).document(memory.id).setData(["payload": payload])
        try check(accountID, generation: generation)
    }

    /// A transaction prevents a new memory from committing after source deletion begins.
    func saveExtracted(_ memory: PersonaMemory, sourceChatID: String, accountID: String, personaID: String) async throws {
        guard auth.currentUserId == accountID, keys.ownerID == accountID, let cipher = keys.currentCipher else { throw PersonaMemoryError.unavailable }
        let generation = keys.generation
        let context = try Self.context(uid: accountID, personaID: personaID, memoryID: memory.id)
        _ = try Self.context(uid: accountID, personaID: personaID, memoryID: sourceChatID)
        let data = try JSONEncoder().encode(memory)
        guard let plaintext = String(data: data, encoding: .utf8) else { throw PersonaMemoryError.invalidRecord }
        let payload = try cipher.encrypt(plaintext, context: context).firestoreData
        let sourceIDs = Set((memory.sourceChatIDs ?? [memory.sourceChatID]) + [sourceChatID])
        for id in sourceIDs { _ = try Self.context(uid: accountID, personaID: personaID, memoryID: id) }
        let sources = sourceIDs.map { db.collection(FirestoreChatRepository.personaCollectionName).document($0) }
        let target = collection(accountID, personaID).document(memory.id)
        try check(accountID, generation: generation)
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                for source in sources {
                    let snapshot = try transaction.getDocument(source)
                    guard let row = snapshot.data(), row["userId"] as? String == accountID,
                          row["personaId"] as? String == personaID, row["personaMemoryDeleting"] as? Bool != true else {
                        throw PersonaMemoryError.invalidRecord
                    }
                }
                transaction.setData(["payload": payload], forDocument: target)
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        try check(accountID, generation: generation)
    }

    /// Re-read the encrypted record inside the transaction so concurrent cleanup cannot restore a source.
    func removeSource(from memory: PersonaMemory, chatID: String, accountID: String, personaID: String) async throws {
        guard auth.currentUserId == accountID, keys.ownerID == accountID, let cipher = keys.currentCipher else { throw PersonaMemoryError.unavailable }
        let generation = keys.generation
        let context = try Self.context(uid: accountID, personaID: personaID, memoryID: memory.id)
        let target = collection(accountID, personaID).document(memory.id)
        try check(accountID, generation: generation)
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(target)
                guard snapshot.exists else { return nil }
                guard let field = EncryptedField(data: snapshot.data()?["payload"]) else { throw PersonaMemoryError.invalidRecord }
                let plaintext = try cipher.decrypt(field, context: context)
                guard let data = plaintext.data(using: .utf8) else { throw PersonaMemoryError.invalidRecord }
                var latest = try JSONDecoder().decode(PersonaMemory.self, from: data)
                guard latest.id == memory.id else { throw PersonaMemoryError.invalidRecord }
                if latest.isDeleted { return nil }
                let sources = latest.sourceChatIDs ?? [latest.sourceChatID]
                guard sources.contains(chatID) else { return nil }
                let remaining = sources.filter { $0 != chatID }
                if let first = remaining.first {
                    latest.sourceChatID = first
                    latest.sourceChatIDs = remaining
                    let encoded = try JSONEncoder().encode(latest)
                    guard let text = String(data: encoded, encoding: .utf8) else { throw PersonaMemoryError.invalidRecord }
                    transaction.setData(["payload": try cipher.encrypt(text, context: context).firestoreData], forDocument: target)
                } else {
                    transaction.deleteDocument(target)
                }
                return nil
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        try check(accountID, generation: generation)
    }

    func progress(accountID: String, personaID: String) async throws -> [String: Int64] {
        guard auth.currentUserId == accountID, keys.ownerID == accountID, let cipher = keys.currentCipher else { throw PersonaMemoryError.unavailable }
        let generation = keys.generation
        let context = try Self.progressContext(uid: accountID, personaID: personaID)
        let ref = db.collection("personaMemories").document(accountID).collection("personas").document(personaID).collection("state").document("extraction")
        let snap = try await ref.getDocument()
        try check(accountID, generation: generation)
        guard snap.exists else { return [:] }
        guard let field = EncryptedField(data: snap.data()?["payload"]) else { throw PersonaMemoryError.invalidRecord }
        let text = try cipher.decrypt(field, context: context)
        guard let data = text.data(using: .utf8) else { throw PersonaMemoryError.invalidRecord }
        return try JSONDecoder().decode([String: Int64].self, from: data)
    }

    func saveProgress(_ progress: [String: Int64], accountID: String, personaID: String) async throws {
        guard auth.currentUserId == accountID, keys.ownerID == accountID, let cipher = keys.currentCipher else { throw PersonaMemoryError.unavailable }
        let generation = keys.generation
        let context = try Self.progressContext(uid: accountID, personaID: personaID)
        let data = try JSONEncoder().encode(progress)
        guard let text = String(data: data, encoding: .utf8) else { throw PersonaMemoryError.invalidRecord }
        let payload = try cipher.encrypt(text, context: context).firestoreData
        try check(accountID, generation: generation)
        let ref = db.collection("personaMemories").document(accountID).collection("personas").document(personaID).collection("state").document("extraction")
        try await ref.setData(["payload": payload])
        try check(accountID, generation: generation)
    }

    func delete(memoryID: String, accountID: String, personaID: String) async throws {
        _ = try Self.context(uid: accountID, personaID: personaID, memoryID: memoryID)
        guard auth.currentUserId == accountID, keys.ownerID == accountID, keys.currentCipher != nil else {
            throw PersonaMemoryError.unavailable
        }
        let generation = keys.generation
        try await collection(accountID, personaID).document(memoryID).delete()
        try check(accountID, generation: generation)
    }
}
