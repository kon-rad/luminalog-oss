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

    func testModelDetailsKeepPinnedLocalModelAndUnknownIDs() {
        let local = Chat(userId: "test", kind: .voice, localModelID: "qwen3-0.6b-4bit")
        let details = ConversationModelDetails(chat: local)
        XCTAssertEqual(details.textModel, "Qwen3 0.6B · qwen3-0.6b-4bit")
        XCTAssertEqual(details.speechToText, "Not recorded")
        XCTAssertEqual(details.textToSpeech, "Not recorded")
        let retired = Chat(userId: "test", localModelID: "retired-pinned-model")
        XCTAssertEqual(ConversationModelDetails(chat: retired).textModel, "retired-pinned-model")
    }

    func testModelDetailsDoNotInferHistoricalProviderOrVoiceFromCurrentPreferences() {
        let chat = Chat(userId: "test", kind: .voice)
        let details = ConversationModelDetails(chat: chat, effectiveVoice: .bella)
        XCTAssertEqual(details.textModel, "Provider · model not recorded")
        XCTAssertEqual(details.speechToText, "Not recorded")
        XCTAssertEqual(details.textToSpeech, "Not recorded")
    }

    func testLiveModelDetailsShowEffectiveSpeechEngineAndVoice() {
        let chat = Chat(userId: "test", kind: .voice, localModelID: "qwen3-0.6b-4bit")
        let neural = ConversationModelDetails(chat: chat, liveSpeech: true, effectiveVoice: .heart)
        XCTAssertEqual(neural.speechToText, "Parakeet TDT 0.6B v3 · on device")
        XCTAssertEqual(neural.textToSpeech, "Kokoro-82M · Heart (af_heart)")
        let fallback = ConversationModelDetails(chat: chat, liveSpeech: true, effectiveVoice: .device)
        XCTAssertEqual(fallback.textToSpeech, "Apple system speech · Device voice")
        let preparing = ConversationModelDetails(chat: chat, liveSpeech: true)
        XCTAssertEqual(preparing.textToSpeech, "Waiting for the first spoken reply")
    }

    func testTextModelDetailsDoNotClaimSpeechEnginesAndLoadingDoesNotClaimModels() {
        let text = ConversationModelDetails(chat: Chat(userId: "test"), liveSpeech: true, effectiveVoice: .heart)
        XCTAssertEqual(text.speechToText, "Not used for text replies")
        XCTAssertEqual(text.textToSpeech, "Not used for text replies")
        let loading = ConversationModelDetails(chat: nil, liveSpeech: true, effectiveVoice: .heart)
        XCTAssertEqual(loading.textModel, "Not available yet")
        XCTAssertEqual(loading.speechToText, "Not available yet")
        XCTAssertEqual(loading.textToSpeech, "Not available yet")
    }


    func testSavedLocalCallDetailsUseRecordedEnginesAndMixedPlaybackVoices() {
        let chat = Chat(userId: "test", kind: .voice, localModelID: "qwen3-0.6b-4bit")
        let messages = [
            ChatMessage(role: .user, text: "Synthetic question", modelUsage: .init(speechToTextModelID: "parakeet-tdt-0.6b-v3")),
            ChatMessage(role: .assistant, text: "Synthetic reply", modelUsage: .init(textModelID: "qwen3-0.6b-4bit", textToSpeechVoiceIDs: ["kokoro-82m:af_heart", "apple-system:device"])),
        ]
        let details = ConversationModelDetails(chat: chat, messages: messages, effectiveVoice: .bella)
        XCTAssertEqual(details.textModel, "Qwen3 0.6B · qwen3-0.6b-4bit")
        XCTAssertEqual(details.speechToText, "Parakeet TDT 0.6B v3 · on device")
        XCTAssertTrue(details.textToSpeech.contains("Heart (af_heart)"))
        XCTAssertTrue(details.textToSpeech.contains("Apple system speech"))
        XCTAssertFalse(details.textToSpeech.contains("Bella"))
        XCTAssertTrue(details.explanation.contains("saved messages"))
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


    func testMixedRecordedAndLegacyMessagesLeaveMissingEnginesUnknown() {
        let chat = Chat(userId: "test", kind: .voice, localModelID: "qwen3-0.6b-4bit")
        let messages = [
            ChatMessage(role: .user, text: "Older unrecorded turn"),
            ChatMessage(role: .assistant, text: "Known playback", modelUsage: .init(textToSpeechVoiceIDs: ["kokoro-82m:af_heart"])),
        ]
        let details = ConversationModelDetails(chat: chat, messages: messages, effectiveVoice: .device)
        XCTAssertEqual(details.speechToText, "Not recorded")
        XCTAssertEqual(details.textToSpeech, "Kokoro-82M · Heart (af_heart)")
        XCTAssertTrue(details.explanation.contains("Messages without recorded usage remain unknown"))
        XCTAssertFalse(details.textToSpeech.contains("Apple"))
        let live = ConversationModelDetails(chat: chat, liveSpeech: true, effectiveVoice: .heart)
        XCTAssertTrue(live.explanation.contains("save actual reply and speech usage"))
    }

    func testHostedReplyDetailsShowTheModelReportedForEachTurn() {
        let details = PromptDetails(systemPrompt: "prompt", messages: [], context: [], textModelID: "selected-venice-model")
        let message = ChatMessage(role: .assistant, text: "Synthetic answer", promptDetails: details)
        for kind in [ChatKind.text, .voice] {
            let chat = Chat(userId: "test", kind: kind)
            XCTAssertEqual(ConversationModelDetails(chat: chat, messages: [message]).textModel, "selected-venice-model")
        }
    }

    func testSavedHostedCallShowsRecordedSpeechWithoutInventingProviderModel() {
        let chat = Chat(userId: "test", kind: .voice)
        let messages = [
            ChatMessage(role: .user, text: "Synthetic question", modelUsage: .init(speechToTextModelID: "parakeet-tdt-0.6b-v3")),
            ChatMessage(role: .assistant, text: "Synthetic answer", modelUsage: .init(textToSpeechVoiceIDs: ["apple-system:device"])),
        ]
        let details = ConversationModelDetails(chat: chat, messages: messages, effectiveVoice: .heart)
        XCTAssertEqual(details.textModel, "Provider · model not recorded")
        XCTAssertEqual(details.speechToText, "Parakeet TDT 0.6B v3 · on device")
        XCTAssertEqual(details.textToSpeech, "Apple system speech · Device voice")
        XCTAssertFalse(details.textToSpeech.contains("Heart"))
    }

}
