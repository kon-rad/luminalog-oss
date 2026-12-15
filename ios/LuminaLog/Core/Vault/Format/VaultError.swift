import Foundation

/// Typed failures of the vault codec and storage. Callers branch on the case,
/// never on the message text.
enum VaultError: Error, Equatable {
    /// A JSON object or binary container does not have the version 1 shape.
    case format(String)
    /// A hash, seal, tag, chain link or count does not match. Treat as tampering or corruption.
    case integrity(String)
    /// The key does not open this vault (wrong recovery code, wrong data key, missing slot).
    case key(String)
    /// The pointer is valid but older than the state the caller already saw.
    case rollback(message: String, seenRevision: Int, foundRevision: Int)
    /// The vault declares a format version this codec cannot use for the attempted operation.
    case unsupportedFormatVersion(message: String, formatVersion: Int)
    /// A conditional put was refused by the store (HTTP 412, or 409 for an in-flight conflict).
    case preconditionFailed(key: String, status: Int)
    /// A commit tried to write a live record over a tombstone without an explicit undelete.
    case tombstonedItem(id: String)
    /// A requested object is absent from the store.
    case missingObject(key: String)
    /// An immutable object already exists at the key with other content, or the store is read-only.
    case storage(String)
}

extension VaultError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .format(let message), .integrity(let message), .key(let message), .storage(let message):
            return message
        case .rollback(let message, _, _), .unsupportedFormatVersion(let message, _):
            return message
        case .preconditionFailed(let key, _):
            return "Precondition failed for \(key)"
        case .tombstonedItem(let id):
            return "Item \(id) is deleted; writing it again needs \"undelete\": true"
        case .missingObject(let key):
            return "Missing object \(key)"
        }
    }

    var isFormatOrIntegrity: Bool {
        switch self {
        case .format, .integrity: return true
        default: return false
        }
    }
}
