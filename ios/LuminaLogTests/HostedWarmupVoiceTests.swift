import XCTest
@testable import LuminaLog

final class HostedWarmupVoiceTests: XCTestCase {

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

    func testEveryNeuralChoiceUsesItsOnDeviceVoiceID() {
        for choice in CallVoiceChoice.allCases where choice.isNeural {
            XCTAssertTrue(["af_heart", "af_bella", "am_adam", "bf_emma"].contains(choice.rawValue))
        }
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
