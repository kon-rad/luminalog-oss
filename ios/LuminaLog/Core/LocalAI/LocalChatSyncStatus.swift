import CryptoKit
import Foundation
import Observation

/// Device-local metadata used to verify the encrypted Firestore queue after a relaunch.
struct LocalChatWriteReceipt: Codable, Equatable, Sendable {
    enum State: String, Codable { case pending, rejected, unconfirmed }
    let accountID: String
    let chatID: String
    let messageID: String?
    let fingerprint: String
    let revision: UUID
    var state: State

    var documentPath: String {
        if let messageID { return "chats/\(chatID)/messages/\(messageID)" }
        return "chats/\(chatID)"
    }
    var field: String { messageID == nil ? "title" : "text" }
    var key: String { Self.hash(accountID) + "-" + Self.hash(documentPath) }

    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Fingerprint the exact encrypted envelope, including its fresh nonce and authentication tag.
    static func fingerprint(of value: Any?) -> String? {
        guard let encrypted = EncryptedField(data: value), encrypted.iv.count == 12, encrypted.tag.count == 16 else { return nil }
        let bytes = encrypted.iv + encrypted.ciphertext + encrypted.tag
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor @Observable
final class LocalChatSyncStatus {
    enum Outcome { case confirmed, rejected, unconfirmed, acknowledged }

    private let directory: URL
    private var receipts: [String: LocalChatWriteReceipt] = [:]
    private var unreadable: Set<String> = []

    init(directory: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? support.appendingPathComponent("LocalChatSyncReceipts", isDirectory: true)
        try? reload()
    }

    func reload() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else {
            receipts = [:]
            unreadable = []
            return
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var loaded: [String: LocalChatWriteReceipt] = [:]
        var damaged: Set<String> = []
        for url in files where url.pathExtension == "json" {
            let key = url.deletingPathExtension().lastPathComponent
            do {
                let record = try JSONDecoder().decode(LocalChatWriteReceipt.self, from: Data(contentsOf: url))
                guard record.key == key, !record.chatID.isEmpty, !record.chatID.contains("/"),
                      record.messageID.map({ !$0.isEmpty && !$0.contains("/") }) ?? true else {
                    damaged.insert(key)
                    continue
                }
                loaded[key] = record
            } catch {
                damaged.insert(key)
            }
        }
        receipts = loaded
        unreadable = damaged
    }

    func begin(accountID: String, chatID: String, messageID: String?, fingerprint: String) throws -> LocalChatWriteReceipt {
        let receipt = LocalChatWriteReceipt(accountID: accountID, chatID: chatID, messageID: messageID,
                                            fingerprint: fingerprint, revision: UUID(), state: .pending)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var localDirectory = directory
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try localDirectory.setResourceValues(resources)
        try persist(receipt)
        return receipt
    }

    /// Only the most recent revision for a document can change its outcome. The
    /// disk check also protects against a completion captured by an older store.
    func resolve(_ receipt: LocalChatWriteReceipt, as outcome: Outcome) throws {
        let url = file(for: receipt)
        guard FileManager.default.fileExists(atPath: url.path) else {
            receipts.removeValue(forKey: receipt.key)
            return
        }
        let latest = try JSONDecoder().decode(LocalChatWriteReceipt.self, from: Data(contentsOf: url))
        guard latest.revision == receipt.revision else {
            receipts[latest.key] = latest
            return
        }
        switch outcome {
        case .acknowledged where latest.state == .pending, .unconfirmed where latest.state == .rejected:
            receipts[latest.key] = latest
        case .confirmed, .acknowledged:
            try FileManager.default.removeItem(at: url)
            receipts.removeValue(forKey: receipt.key)
        case .rejected, .unconfirmed:
            var changed = latest
            changed.state = outcome == .rejected ? .rejected : .unconfirmed
            try persist(changed)
        }
    }

    func pending(for accountID: String) -> [LocalChatWriteReceipt] {
        receipts.values.filter { $0.accountID == accountID && $0.state == .pending }
    }

    func pendingCount(accountID: String) -> Int { pending(for: accountID).count }

    /// Includes issues for rejected parent creates which disappear from the chat list.
    func issueCount(accountID: String) -> Int {
        let prefix = LocalChatWriteReceipt.hash(accountID) + "-"
        return receipts.values.filter { $0.accountID == accountID && $0.state != .pending }.count
            + unreadable.filter { $0.hasPrefix(prefix) }.count
    }

    func issue(accountID: String, chatID: String) -> String? {
        let records = receipts.values.filter { $0.accountID == accountID && $0.chatID == chatID }
        if records.contains(where: { $0.state == .rejected }) {
            return "An encrypted change failed to sync. Check the conversation. You may need to enter the missing text again."
        }
        if records.contains(where: { $0.state == .unconfirmed }) {
            return "Argo could not confirm an encrypted change on the server. Check the conversation on a connected device."
        }
        return records.isEmpty ? nil : "Waiting to confirm encrypted changes."
    }

    func acknowledgeIssues(accountID: String) throws {
        for receipt in receipts.values where receipt.accountID == accountID && receipt.state != .pending {
            try resolve(receipt, as: .acknowledged)
        }
        // An unreadable receipt has no recoverable payload. Remove it only on
        // the originating owner's explicit dismissal, using the filename's owner hash.
        let prefix = LocalChatWriteReceipt.hash(accountID) + "-"
        for key in unreadable where key.hasPrefix(prefix) {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(key + ".json"))
            unreadable.remove(key)
        }
    }

    private func file(for receipt: LocalChatWriteReceipt) -> URL {
        directory.appendingPathComponent(receipt.key + ".json")
    }

    private func persist(_ receipt: LocalChatWriteReceipt) throws {
        let data = try JSONEncoder().encode(receipt)
        try data.write(to: file(for: receipt), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        receipts[receipt.key] = receipt
        unreadable.remove(receipt.key)
    }
}
