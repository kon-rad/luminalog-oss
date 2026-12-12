import XCTest
import CryptoKit
@testable import LuminaLog

final class VoiceCallMappingTests: XCTestCase {
    private func cipher() -> FieldCipher { FieldCipher(key: SymmetricKey(size: .bits256)) }

    func testPromptDetailsAreEncryptedAndRoundTripThroughMessageAndRecovery() throws {
        let cipher = cipher()
        let details = PromptDetails(
            systemPrompt: "Synthetic system instruction",
            messages: [.init(role: "user", content: "Synthetic question")],
            context: [.init(title: "Retrieved entries", content: "Synthetic retrieved excerpt")]
        )
        let message = ChatMessage(role: .assistant, text: "Synthetic reply", promptDetails: details)
        let fields = try message.firestoreData(cipher: cipher)
        let encrypted = try XCTUnwrap(fields["promptDetails"] as? [String: Any])
        let envelope = String(decoding: try JSONSerialization.data(withJSONObject: encrypted), as: UTF8.self)
        XCTAssertFalse(envelope.contains("Synthetic"))
        XCTAssertFalse(envelope.contains("systemPrompt"))
        XCTAssertEqual(ChatMessage(documentId: message.id, data: fields, cipher: cipher)?.promptDetails, details)
        XCTAssertEqual(try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message)), message)
    }

    func testHistoricalCorruptOrPlaintextPromptDetailsPreserveTheReply() throws {
        let cipher = cipher()
        let message = ChatMessage(role: .assistant, text: "Synthetic historical reply")
        var fields = try message.firestoreData(cipher: cipher)
        XCTAssertNil(ChatMessage(documentId: message.id, data: fields, cipher: cipher)?.promptDetails)
        for invalid: Any in ["plaintext", fields["text"]!, try cipher.sealed("broken JSON", "messages.promptDetails")] {
            fields["promptDetails"] = invalid
            let restored = try XCTUnwrap(ChatMessage(documentId: message.id, data: fields, cipher: cipher))
            XCTAssertEqual(restored.text, message.text)
            XCTAssertNil(restored.promptDetails)
        }
    }

    func testOversizedPromptStillSavesTheTranscriptAndTheReasonDetailsAreUnavailable() throws {
        let cipher = cipher()
        let details = PromptDetails(systemPrompt: String(repeating: "a", count: 751_000), messages: [], context: [])
        let message = ChatMessage(role: .assistant, text: "Synthetic reply", promptDetails: details)
        let fields = try message.firestoreData(cipher: cipher)
        XCTAssertNil(fields["promptDetails"])
        let restored = try XCTUnwrap(ChatMessage(documentId: message.id, data: fields, cipher: cipher))
        XCTAssertEqual(restored.text, message.text)
        XCTAssertEqual(restored.promptDetailsExceededStorageLimit, true)
    }

    func testMessageSourceDecodesRichFields() throws {
        let c = cipher()
        let data: [String: Any] = [
            "journalId": "e1",
            "type": "note",
            "date": "2026-06-01",
            "score": 0.82,
            "title": try c.sealed("My Title", "messages.sources.0.title"),
            "snippet": try c.sealed("snippet text", "messages.sources.0.snippet"),
        ]
        let src = try XCTUnwrap(try MessageSource(data: data, cipher: c, index: 0))
        XCTAssertEqual(src.journalId, "e1")
        XCTAssertEqual(src.type, "note")
        XCTAssertEqual(src.date, "2026-06-01")
        XCTAssertEqual(src.score, 0.82, accuracy: 0.001)
        XCTAssertEqual(src.title, "My Title")
        XCTAssertEqual(src.snippet, "snippet text")
    }

    func testChatDecodesVoiceFields() throws {
        let c = cipher()
        let data: [String: Any] = [
            "userId": "u1",
            "kind": "voice",
            "title": try c.sealed("Evening call", "chats.title"),
            "voiceStatus": "completed",
            "endedReason": "customer-ended-call",
            "recordingPath": "voice/u1/call_1.wav",
            "recordingDurationSeconds": 42.0,
            "rawTranscript": try c.sealed("AI: hi\nUser: hello", "chats.rawTranscript"),
        ]
        let chat = try XCTUnwrap(Chat(documentId: "c1", data: data, cipher: c))
        XCTAssertEqual(chat.voiceStatus, "completed")
        XCTAssertEqual(chat.endedReason, "customer-ended-call")
        XCTAssertEqual(chat.recordingPath, "voice/u1/call_1.wav")
        XCTAssertEqual(chat.recordingDurationSeconds, 42.0)
        XCTAssertEqual(chat.rawTranscript, "AI: hi\nUser: hello")
    }

    func testLocalVoiceUsageIsEncryptedAndSurvivesMappingAndRecoveryCoding() throws {
        let cipher = cipher()
        let usage = ConversationModelUsage(textModelID: "qwen3-0.6b-4bit", speechToTextModelID: "parakeet-tdt-0.6b-v3", textToSpeechVoiceIDs: ["kokoro-82m:af_heart", "apple-system:device"])
        let message = ChatMessage(role: .assistant, text: "Synthetic reply", modelUsage: usage)
        let fields = try message.firestoreData(cipher: cipher)
        XCTAssertNotNil(fields["modelUsage"] as? [String: Any])
        let wire = String(decoding: try JSONSerialization.data(withJSONObject: fields["modelUsage"]!), as: UTF8.self)
        XCTAssertFalse(wire.contains("qwen3"))
        XCTAssertFalse(wire.contains("af_heart"))
        XCTAssertFalse(wire.contains("textModelID"))
        let restored = try XCTUnwrap(ChatMessage(documentId: message.id, data: fields, cipher: cipher))
        XCTAssertEqual(restored.modelUsage, usage)
        XCTAssertEqual(restored.text, message.text)
        let recovery = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(recovery.modelUsage, usage)
    }

    func testLegacyAndUnreadableUsagePreserveTranscriptWithoutInventingEngines() throws {
        let cipher = cipher()
        let message = ChatMessage(role: .user, text: "Synthetic legacy text")
        var fields = try message.firestoreData(cipher: cipher)
        XCTAssertNil(fields["modelUsage"])
        XCTAssertNil(ChatMessage(documentId: message.id, data: fields, cipher: cipher)?.modelUsage)
        for unreadable: Any in ["plaintext is not accepted", fields["text"]!, try cipher.sealed("not JSON", "messages.modelUsage")] {
            fields["modelUsage"] = unreadable
            let restored = try XCTUnwrap(ChatMessage(documentId: message.id, data: fields, cipher: cipher))
            XCTAssertEqual(restored.text, message.text)
            XCTAssertNil(restored.modelUsage)
        }
    }


}
