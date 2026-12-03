import XCTest
@testable import LuminaLog

@MainActor final class LocalChatSyncStatusTests: XCTestCase {
    func testRestartAndStaleCompletionsKeepTheLatestOwnerScopedReceipt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = LocalChatSyncStatus(directory: directory)
        let old = try first.begin(accountID: "a", chatID: "chat", messageID: "m", fingerprint: "one")
        let restored = LocalChatSyncStatus(directory: directory)
        XCTAssertEqual(restored.pending(for: "a"), [old])
        XCTAssertEqual(restored.pendingCount(accountID: "b"), 0)
        let retry = try restored.begin(accountID: "a", chatID: "chat", messageID: "m", fingerprint: "two")
        try first.resolve(old, as: .rejected)
        let latest = LocalChatSyncStatus(directory: directory)
        XCTAssertEqual(latest.pending(for: "a"), [retry])
        try latest.resolve(retry, as: .unconfirmed)
        try latest.resolve(retry, as: .rejected)
        try latest.resolve(retry, as: .unconfirmed)
        XCTAssertTrue(latest.issue(accountID: "a", chatID: "chat")?.contains("failed to sync") == true)
        XCTAssertEqual(latest.issueCount(accountID: "a"), 1)
        XCTAssertEqual(latest.issueCount(accountID: "b"), 0)
        XCTAssertNotNil(latest.issue(accountID: "a", chatID: "chat"))

        let final = LocalChatSyncStatus(directory: directory)
        XCTAssertEqual(final.issueCount(accountID: "a"), 1)
        let replacement = try final.begin(accountID: "a", chatID: "chat", messageID: "m", fingerprint: "three")
        try final.resolve(replacement, as: .confirmed)
        XCTAssertNil(LocalChatSyncStatus(directory: directory).issue(accountID: "a", chatID: "chat"))
    }

    func testUnwritableReceiptStorePreventsQueueAcceptance() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let status = LocalChatSyncStatus(directory: path)
        XCTAssertThrowsError(try status.begin(accountID: "owner", chatID: "chat", messageID: nil, fingerprint: "hash"))
    }
}
