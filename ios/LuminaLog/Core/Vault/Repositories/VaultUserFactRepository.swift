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
        try await saveBatch([fact], progress: nil)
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
        try await saveBatch([], progress: state)
    }

    func saveBatch(_ facts: [UserFact], progress state: UserFactExtractionState?) async throws {
        guard let cipher = try? session.key().fieldCipher else { throw UserFactRepositoryError.keyUnavailable }
        var changes = try facts.map { fact in
            VaultDocumentMapping.replace(try VaultDocumentMapping.record(
                Self.spec, documentId: fact.id, data: try fact.firestoreData(cipher: cipher)))
        }
        if let state, let update = try await progressMutation(state) { changes.append(update) }
        guard !changes.isEmpty else { return }
        try await session.stage(changes)
        for fact in facts { index.insert(fact.id) }
        forget()
    }

    private func progressMutation(_ state: UserFactExtractionState) async throws -> VaultMutation? {
        // Only the fields the reconciler owns, each replaced whole. `learning` is not sent.
        let progress = state.firestoreData().filter { UserFactExtractionState.progressFields.contains($0.key) }
        guard let existing = try await session.recordForSave(id: VaultRecordIds.factExtractionState) else {
            let draft = try VaultDocumentMapping.record(
                Self.stateSpec, documentId: Self.stateDocumentId, data: progress)
            return VaultDocumentMapping.replace(draft)
        }
        var patch = VaultRecordPatch()
        for key in progress.keys.sorted() {
            if let value = progress[key] { patch.meta[key] = try VaultDocumentMapping.plainJSON(value) }
        }
        guard patch.meta.keys.contains(where: { existing["meta"]?[$0] != patch.meta[$0] }) else { return nil }
        return .upsert(VaultUpsert(id: VaultRecordIds.factExtractionState, itemType: Self.stateSpec.type,
            baseRev: existing["rev"]?.safeInt, result: patch.applied(to: existing), patch: patch,
            onDivergence: .overwrite, contentFields: []))
    }
}
