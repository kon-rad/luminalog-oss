import XCTest
import CryptoKit
@testable import LuminaLog

final class ChatMappingTests: XCTestCase {
    func testLocalMarkerAndEncryptedFieldsSurviveSync() throws {
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        let chat = Chat(userId: "u", title: "Private title", journalTitle: "Private focal", localModelID: "retired")
        var fields = try chat.firestoreData(cipher: cipher)
        XCTAssertNil(fields["journalTitle"])
        XCTAssertNotNil(fields["title"] as? [String: Any])
        XCTAssertEqual(Chat(documentId: chat.id, data: fields, cipher: cipher)?.localModelID, "retired")
        for malformed: Any in [NSNull(), false, 1, ""] {
            fields["localModelID"] = malformed
            XCTAssertEqual(Chat(documentId: chat.id, data: fields, cipher: cipher)?.localModelID, "")
        }
        fields.removeValue(forKey: "localModelID")
        XCTAssertNil(Chat(documentId: chat.id, data: fields, cipher: cipher)?.localModelID)
    }

    func testDecodesPendingRecordingKey() throws {
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        let data: [String: Any] = [
            "userId": "u1",
            "kind": "voice",
            "pendingRecordingKey": "users/u1/voice-staging/c.wav",
        ]
        let chat = try XCTUnwrap(Chat(documentId: "chat_1", data: data, cipher: cipher))
        XCTAssertEqual(chat.pendingRecordingKey, "users/u1/voice-staging/c.wav")
        XCTAssertNil(chat.recordingPath)
    }

    func testMirrorIdRoundTrips() throws {
        let cipher = FieldCipher(key: SymmetricKey(size: .bits256))
        let chat = Chat(userId: "u", kind: .text, title: "New chat", journalTitle: "Mirror · Morning, Oct 3", mirrorId: "2026-10-03_morning")
        let decoded = try XCTUnwrap(Chat(documentId: chat.id, data: chat.firestoreData(cipher: cipher), cipher: cipher))
        XCTAssertEqual(decoded.mirrorId, "2026-10-03_morning")
        XCTAssertNil(decoded.journalId)
    }
}
