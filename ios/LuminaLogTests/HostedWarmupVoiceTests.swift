import XCTest
@testable import LuminaLog

final class HostedWarmupVoiceTests: XCTestCase {

    @MainActor
    func testLocalReadinessReleasesSlowNetwork() async {
        let result = await HostedWarmupVoice.whileLoading {} fetch: {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            return [1]
        }
        XCTAssertNil(result)
    }

    @MainActor
    func testServerCanSpeakBeforeWarmup() async {
        let result = await HostedWarmupVoice.whileLoading {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        } fetch: { [0.5] }
        XCTAssertEqual(result, [0.5])
    }

    func testStartupVoices() {
        for choice in CallVoiceChoice.allCases {
            switch choice {
            case .device, .personal: XCTAssertNil(choice.startupVoice)
            default: XCTAssertEqual(choice.startupVoice, choice)
            }
        }
    }

    func testPCMBytesBecomeFloatsInRange() {
        // 0, +16384, -16384, +32767, -32768 as signed 16-bit little-endian.
        let data = Data([0x00, 0x00, 0x00, 0x40, 0x00, 0xC0, 0xFF, 0x7F, 0x00, 0x80])
        let samples = HostedWarmupVoice.samples(fromPCM16: data)
        XCTAssertEqual(samples.count, 5)
        XCTAssertEqual(samples[0], 0, accuracy: 0.0001)
        XCTAssertEqual(samples[1], 0.5, accuracy: 0.0001)
        XCTAssertEqual(samples[2], -0.5, accuracy: 0.0001)
        XCTAssertEqual(samples[3], 1, accuracy: 0.0001)
        XCTAssertEqual(samples[4], -1, accuracy: 0.0001)
    }

    func testAnOddTrailingByteIsIgnored() {
        XCTAssertEqual(HostedWarmupVoice.samples(fromPCM16: Data([0x00, 0x40, 0x01])).count, 1)
        XCTAssertTrue(HostedWarmupVoice.samples(fromPCM16: Data()).isEmpty)
    }

    func testTheRequestCarriesTheSelectedVoiceID() async throws {
        let seen = Seen()
        let samples = try await HostedWarmupVoice.synthesize("Hello there.", voice: .emma) { request in
            await seen.set(request)
            return Data([0x00, 0x40, 0x00, 0xC0])
        }
        let request = await seen.value
        XCTAssertEqual(request, .init(text: "Hello there.", voice: "bf_emma"))
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(HostedWarmupVoice.voiceID(for: .emma), "venice-kokoro:bf_emma")
    }

    func testHostedVoiceChoicesMatchServerAllowlist() {
        XCTAssertEqual(Set(CallVoiceChoice.allCases.filter(\.hasHostedCopy).map(\.rawValue)),
                       ["af_heart", "af_bella", "af_nicole", "af_sarah", "bf_emma",
                        "am_adam", "am_michael", "am_puck", "bm_george", "bm_fable"])
    }

    func testEmptyAudioIsAFailure() async {
        do {
            _ = try await HostedWarmupVoice.synthesize("Hi.", voice: .heart) { _ in Data() }
            XCTFail("expected a failure")
        } catch {}
    }

    func testASlowReplyTimesOut() async {
        let started = Date()
        do {
            _ = try await HostedWarmupVoice.synthesize("Hi.", voice: .heart, timeoutSeconds: 0.1) { _ in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return Data([0x00, 0x40])
            }
            XCTFail("expected a timeout")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        }
    }

    private actor Seen {
        var value: HostedWarmupVoice.Request?
        func set(_ request: HostedWarmupVoice.Request) { value = request }
    }
}

final class WarmupSpeechToTextTests: XCTestCase {

    private struct Fixed: VoiceSpeechToText {
        let text: String
        var modelIdentifier: String? { "local-model" }
        func transcribe(_ samples: [Float]) async throws -> String { text }
    }

    private struct Boom: Error {}

    func testWAVHeaderDescribesSixteenBitMono() {
        let data = HostedWarmupSpeech.wav(from: [0, 0.5, -1], sampleRate: 16_000)
        XCTAssertEqual(data.count, 44 + 6)
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: data[8..<16], as: UTF8.self), "WAVEfmt ")
        XCTAssertEqual(data[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }, 16_000)
        XCTAssertEqual(data[40..<44].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }, 6)
        XCTAssertEqual(data[46..<48].withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }, 16_383)
        XCTAssertEqual(data[48..<50].withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }, -32_767)
    }

    func testNonFiniteSamplesBecomeSilenceInsteadOfTrapping() {
        let data = HostedWarmupSpeech.wav(from: [.nan, .infinity, -.infinity], sampleRate: 16_000)
        XCTAssertEqual(data.count, 44 + 6)
        XCTAssertTrue(data[44...].allSatisfy { $0 == 0 })
    }

    func testHostedRecognizerAnswersWhileThePhoneIsStillLoading() async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let local = Task<any VoiceSpeechToText, Error> {
            for await _ in gate {}
            return Fixed(text: "from phone")
        }
        let speech = WarmupSpeechToText(local: local)
        speech.setRemote { _ in "from server" }

        let first = try await speech.transcribe([0.1])
        XCTAssertEqual(first, "from server")
        XCTAssertEqual(speech.modelIdentifier, HostedWarmupSpeech.modelID)

        open.finish()
        _ = try await local.value
        for _ in 0..<50 where !speech.isLocalReady { try await Task.sleep(nanoseconds: 10_000_000) }
        let second = try await speech.transcribe([0.1])
        XCTAssertEqual(second, "from phone")
        XCTAssertEqual(speech.modelIdentifier, "local-model")
    }

    func testAFailingHostedRecognizerWaitsForThePhoneAndStopsBeingTried() async throws {
        let calls = Counter()
        let local = Task<any VoiceSpeechToText, Error> {
            try await Task.sleep(nanoseconds: 50_000_000)
            return Fixed(text: "from phone")
        }
        let speech = WarmupSpeechToText(local: local)
        speech.setRemote { _ in
            await calls.add()
            throw Boom()
        }
        let text = try await speech.transcribe([0.1])
        XCTAssertEqual(text, "from phone")
        let made = await calls.value
        XCTAssertEqual(made, 1)
    }

    func testWithoutAHostedRecognizerItWaitsForThePhone() async throws {
        let local = Task<any VoiceSpeechToText, Error> { Fixed(text: "from phone") }
        let text = try await WarmupSpeechToText(local: local).transcribe([0.1])
        XCTAssertEqual(text, "from phone")
    }

    func testHostedTranscriptionIsTrimmedAndTimesOut() async throws {
        let text = try await HostedWarmupSpeech.transcribe([0.1], sampleRate: 16_000) { _ in .init(text: "  hello \n") }
        XCTAssertEqual(text, "hello")
        do {
            _ = try await HostedWarmupSpeech.transcribe([0.1], sampleRate: 16_000, timeoutSeconds: 0.1) { _ in
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return .init(text: "late")
            }
            XCTFail("expected a timeout")
        } catch {}
    }

    private actor Counter {
        var value = 0
        func add() { value += 1 }
    }
}

import CryptoKit

final class PersonalSpeechPacketTests: XCTestCase {
    func testEncryptedPacketAndAudioValidation() throws {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let prompt = Data(repeating: 5, count: 4096)
        let client = try PersonalSpeechPacket(publicKey: key, owner: "test-owner",
                                              prompt: prompt, text: "Fictional phrase.")
        let bytes = try XCTUnwrap(client.request.packet)
        XCTAssertNil(bytes.range(of: Data("Fictional phrase.".utf8)))
        XCTAssertNil(bytes.range(of: prompt))
        XCTAssertThrowsError(try client.open(Data(repeating: 0, count: 508)))
        XCTAssertThrowsError(try client.open(Data()))
    }

    func testRejectMissingAccountAndInvalidPromptBeforeSending() {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        for (id, size) in [("", 4096), ("test", 0), ("test", 4095), ("test", 516096)] {
            XCTAssertThrowsError(try PersonalSpeechPacket(publicKey: key, owner: id,
                prompt: Data(repeating: 1, count: size), text: "Fictional phrase."))
        }
    }
}
