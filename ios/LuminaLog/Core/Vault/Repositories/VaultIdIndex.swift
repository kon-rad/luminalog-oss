import Foundation

/// The IDs of every live record of one generic type (report, memory).
///
/// The catalog lists entries and conversations only, so the first listing of
/// another type on a device has to come from the resolved vault head, which
/// reads the whole vault. This index does that once per device, keeps the IDs
/// (never content) in a file, and keeps them current with this device's own
/// writes. A listing older than `refreshAfter` is read again in the background,
/// so a record written on another device appears without blocking a screen.
/// Records themselves are then fetched by ID through the catalog.
@MainActor
final class VaultIdIndex {

    private let session: VaultSession
    private let type: String
    private let file: URL?
    private let refreshAfter: TimeInterval
    private var loaded: Set<String>?
    private var loadedAtMs = 0
    private var refreshing = false

    init(session: VaultSession, type: String, directory: URL? = nil, refreshAfter: TimeInterval = 24 * 3600) {
        self.session = session
        self.type = type
        self.file = directory?.appendingPathComponent("ids-\(type).json")
        self.refreshAfter = refreshAfter
    }

    /// Every ID of the type, in byte order.
    func ids() async throws -> [String] {
        if loaded == nil { readFile() }
        if loaded == nil {
            try await readHead()
        } else if Double(session.now() - loadedAtMs) / 1000 > refreshAfter, !refreshing {
            refreshing = true
            Task { [weak self] in
                try? await self?.readHead()
                self?.refreshing = false
            }
        }
        return (loaded ?? []).sorted(by: VaultState.codeUnitLess)
    }

    /// A record this device wrote. No effect before the first listing, which will include it.
    func insert(_ id: String) {
        guard loaded != nil else { return }
        loaded?.insert(id)
        writeFile()
    }

    func remove(_ ids: [String]) {
        guard loaded != nil else { return }
        loaded?.subtract(ids)
        writeFile()
    }

    private func readHead() async throws {
        let records = try await session.allRecords(type: type)
        loaded = Set(records.compactMap { $0["id"]?.stringValue })
        loadedAtMs = session.now()
        writeFile()
    }

    private func readFile() {
        guard let file, let data = try? Data(contentsOf: file), let json = try? VaultJSON.parse(data),
              json["vaultId"]?.stringValue == session.vaultId, let at = json["loadedAtMs"]?.safeInt,
              let ids = json["ids"]?.arrayValue else { return }
        loaded = Set(ids.compactMap(\.stringValue))
        loadedAtMs = at
    }

    private func writeFile() {
        guard let file, let loaded else { return }
        let json: VaultJSON = [
            "vaultId": .string(session.vaultId), "loadedAtMs": .int(loadedAtMs),
            "ids": .array(loaded.sorted().map { .string($0) }),
        ]
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(json.encodedString().utf8).write(
            to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
