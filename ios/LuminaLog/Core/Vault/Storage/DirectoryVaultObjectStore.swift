import Foundation

/// A store over a local directory: a downloaded copy of a vault, or a vault
/// kept on disk for tests. Keys map to relative paths under the root.
///
/// Conditions are checked and applied inside the actor, which is safe within
/// one process. It is not a lock against another process writing the same
/// directory.
actor DirectoryVaultObjectStore: VaultObjectStore {

    let root: URL
    let readOnly: Bool

    init(root: URL, readOnly: Bool = false) {
        self.root = root.resolvingSymlinksInPath()
        self.readOnly = readOnly
    }

    private func url(for key: String) throws -> URL {
        let invalid = VaultError.format("Invalid object key \(key)")
        if key.isEmpty || key.hasPrefix("/") || key.contains("\\") || key.unicodeScalars.contains(where: { $0.value == 0 }) {
            throw invalid
        }
        var url = root
        for part in key.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." || part == ".." { throw invalid }
            url.appendPathComponent(String(part))
        }
        return url
    }

    private func isFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    func get(_ key: String) throws -> VaultStoredObject? {
        let url = try url(for: key)
        guard isFile(url) else { return nil }
        let bytes = try Data(contentsOf: url)
        return VaultStoredObject(bytes: bytes, etag: VaultEtag.content(bytes))
    }

    @discardableResult
    func put(_ key: String, bytes: Data, condition: VaultPutCondition) throws -> String {
        if readOnly { throw VaultError.storage("This directory store is read-only") }
        let url = try url(for: key)
        switch condition {
        case .none:
            break
        case .ifNoneMatch:
            if FileManager.default.fileExists(atPath: url.path) { throw VaultError.preconditionFailed(key: key, status: 412) }
        case .ifMatch(let etag):
            if try get(key)?.etag != etag { throw VaultError.preconditionFailed(key: key, status: 412) }
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url, options: .atomic)
        return VaultEtag.content(bytes)
    }

    func list(prefix: String) throws -> [String] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return []
        }
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var keys: [String] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(rootPath) else { continue }
            let key = String(path.dropFirst(rootPath.count))
            if key.utf8.starts(with: prefix.utf8) { keys.append(key) }
        }
        return keys.sorted(by: VaultState.codeUnitLess)
    }
}
