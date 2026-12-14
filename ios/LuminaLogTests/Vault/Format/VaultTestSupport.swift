import XCTest
@testable import LuminaLog

/// Shared access to the format fixtures (`packages/argo-vault/fixtures/v1`),
/// which the test bundle carries as a folder reference.
enum VaultFixtures {

    private final class BundleToken {}

    static var root: URL {
        get throws {
            let bundle = Bundle(for: BundleToken.self)
            return try XCTUnwrap(bundle.url(forResource: "v1", withExtension: nil), "fixtures/v1 is not in the test bundle")
        }
    }

    static func json(_ name: String) throws -> VaultJSON {
        try VaultJSON.parse(try Data(contentsOf: try root.appendingPathComponent(name)))
    }

    /// The public test data key from `keys.json`.
    static func key() throws -> VaultKey {
        let hex = try XCTUnwrap(try json("keys.json")["dekHex"]?.stringValue)
        return try VaultKey(rawBytes: data(hex: hex))
    }

    /// The public test recovery code from `keys.json`.
    static func recoveryCode() throws -> String {
        try XCTUnwrap(try json("keys.json")["recoveryCode"]?.stringValue)
    }

    static func directoryStore(_ name: String) throws -> DirectoryVaultObjectStore {
        DirectoryVaultObjectStore(root: try root.appendingPathComponent(name), readOnly: true)
    }

    /// Every object of one fixture vault, keyed by object key.
    static func objects(_ name: String) async throws -> [String: Data] {
        let store = try directoryStore(name)
        var out: [String: Data] = [:]
        for key in try await store.list(prefix: "") {
            out[key] = try await store.get(key)?.bytes
        }
        return out
    }

    static func memoryStore(_ name: String) async throws -> InMemoryVaultObjectStore {
        InMemoryVaultObjectStore(objects: try await objects(name))
    }

    static func data(hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return data
    }
}

/// Runs an async throwing expression and returns the `VaultError` it throws.
func vaultError<T>(
    _ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line
) async -> VaultError? {
    do {
        _ = try await expression()
        XCTFail("Expected a VaultError, but nothing was thrown", file: file, line: line)
        return nil
    } catch let error as VaultError {
        return error
    } catch {
        XCTFail("Expected a VaultError, got \(error)", file: file, line: line)
        return nil
    }
}

extension VaultError {
    var isIntegrity: Bool { if case .integrity = self { return true } else { return false } }
    var isFormat: Bool { if case .format = self { return true } else { return false } }
    var isKey: Bool { if case .key = self { return true } else { return false } }
    var isRollback: Bool { if case .rollback = self { return true } else { return false } }
    var isUnsupportedVersion: Bool { if case .unsupportedFormatVersion = self { return true } else { return false } }
    var isPreconditionFailed: Bool { if case .preconditionFailed = self { return true } else { return false } }
}
