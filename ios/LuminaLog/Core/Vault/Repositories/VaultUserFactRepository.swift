import Foundation

/// `UserFactRepository` on a vault account. A fact is one `memory` record whose
/// ID is the fact's ID; the extraction bookkeeping is the record `state:extraction`.
///
/// The catalog has no listing route for memories, so the list of fact IDs comes
/// from `VaultIdIndex` (one read of the vault head per device, then a file).
/// The facts themselves are fetched by ID and kept decoded for the session, so
/// a conversation turn that asks for the facts again reads nothing.
@MainActor
final class VaultUserFactRepository: UserFactRepository {

    private static let spec = VaultDocumentSpec.userFact
    private static let stateSpec = VaultDocumentSpec.factState
    private static let stateDocumentId = "extraction"

    let session: VaultSession
    private let index: VaultIdIndex
    private var memo: [UserFact]?
    private var memoIds: Set<String> = []

    init(session: VaultSession, indexDirectory: URL? = nil) {
        self.session = session
        self.index = VaultIdIndex(session: session, type: Self.spec.type, directory: indexDirectory)
        // A fact changed by a commit, here or on another device, is read again.
        session.observe { [weak self] ids in
            guard let self, self.memo != nil, ids.contains(where: self.memoIds.contains) else { return }
            self.memo = nil
        }
    }

    private func forget() { memo = nil }

    // MARK: - Facts

    func all() async throws -> [UserFact] {
        if let memo { return memo }
        guard let key = try? session.key() else { return [] }
        let ids = try await index.ids()
        let records = try await session.records(ids: ids)
        let cipher = key.fieldCipher
        var facts: [UserFact] = []
        for id in ids {
            guard let record = records[id], record["t"]?.stringValue == Self.spec.type else { continue }
            let decoded: UserFact? = session.decode(record) {
                try? UserFact(firestore: VaultDocumentMapping.document(Self.spec, record: record), id: id, cipher: cipher)
            }
            if let decoded { facts.append(decoded) }
        }
        facts.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        memo = facts
        memoIds = Set(ids)
        return facts
    }

    func cached(accountID: String) async throws -> [UserFact] {
        guard session.uid == accountID, !session.disposed else { throw UserFactRepositoryError.signedOut }
        return memo ?? []
    }

    func save(_ fact: UserFact) async throws {
        guard let key = try? session.key() else { throw UserFactRepositoryError.keyUnavailable }
        let draft = try VaultDocumentMapping.record(
            Self.spec, documentId: fact.id, data: try fact.firestoreData(cipher: key.fieldCipher))
        try await session.stage([VaultDocumentMapping.replace(draft)])
        index.insert(fact.id)
        forget()
    }

    func delete(id: String) async throws {
        try await session.stage([.delete(id: id, itemType: Self.spec.type, deletedAtMs: session.now())])
        index.remove([id])
        forget()
    }

    func deleteAll() async throws {
        let ids = try await index.ids()
        let at = session.now()
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(start + VaultSyncEngine.maxMutations, ids.count)])
            try await session.stage(chunk.map { .delete(id: $0, itemType: Self.spec.type, deletedAtMs: at) })
            start += chunk.count
        }
        index.remove(ids)
        forget()
    }

    // MARK: - Extraction state

    private func stateRecord() async throws -> VaultJSONObject? {
        guard let record = try await session.record(id: VaultRecordIds.factExtractionState),
              record["t"]?.stringValue == Self.stateSpec.type else { return nil }
        return record
    }

    func state() async throws -> UserFactExtractionState {
        guard let record = try await stateRecord() else { return UserFactExtractionState() }
        return UserFactExtractionState(firestore: VaultDocumentMapping.document(Self.stateSpec, record: record))
    }

    func saveState(_ state: UserFactExtractionState) async throws {
        let draft = try VaultDocumentMapping.record(
            Self.stateSpec, documentId: Self.stateDocumentId, data: state.firestoreData())
        try await session.stage([VaultDocumentMapping.replace(draft)])
    }

    func saveExtractionProgress(_ state: UserFactExtractionState) async throws {
        // Only the fields the reconciler owns, each replaced whole. `learning` is not sent.
        let progress = state.firestoreData().filter { UserFactExtractionState.progressFields.contains($0.key) }
        guard let existing = try await stateRecord() else {
            let draft = try VaultDocumentMapping.record(
                Self.stateSpec, documentId: Self.stateDocumentId, data: progress)
            try await session.stage([VaultDocumentMapping.replace(draft)])
            return
        }
        var patch = VaultRecordPatch()
        for key in progress.keys.sorted() {
            if let value = progress[key] { patch.meta[key] = try VaultDocumentMapping.plainJSON(value) }
        }
        try await session.stagePatch(existing, itemType: Self.stateSpec.type, patch: patch, onDivergence: .overwrite)
    }
}
