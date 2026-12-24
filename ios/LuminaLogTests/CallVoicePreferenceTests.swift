import FluidAudio
import XCTest
import os
@testable import LuminaLog

private enum TestVoiceError: Error { case unavailable }

private struct TestSpeech: VoiceFrameClassifying, VoiceSpeechToText, VoiceTextToSpeech {
    func probability(for frame: [Float]) async throws -> Float { 0 }
    func reset() async {}
    func transcribe(_ samples: [Float]) async throws -> String { "" }
    func synthesize(_ text: String) async throws -> [Float] { [] }
}

private actor TestVoiceEngines: LocalVoiceEngineProviding {
    var shouldFail = false
    var prepared: [CallVoiceChoice] = []

    func prepare(status: @escaping @Sendable (String) -> Void) async throws -> LocalVoiceEngineSet {
        status("Loading")
        return LocalVoiceEngineSet(classifier: TestSpeech(), speechToText: TestSpeech(),
                                   neuralVoice: TestSpeech(), systemVoice: TestSpeech())
    }

    func prepareVoice(_ choice: CallVoiceChoice) async throws {
        prepared.append(choice)
        if shouldFail { throw TestVoiceError.unavailable }
    }

    func unload() async {}
    func setFailure(_ value: Bool) { shouldFail = value }
}

@MainActor
final class CallVoicePreferenceTests: XCTestCase {
    func testPersonalPhraseKeepsFramesInOrderAcrossProducerStalls() async throws {
        let (frames, feed) = AsyncThrowingStream<[Float], Error>.makeStream()
        let producer = Task {
            feed.yield([0, 0.25])
            try await Task.sleep(for: .milliseconds(200))
            feed.yield([])
            feed.yield([0.5, -0.5])
            feed.finish()
        }
        let clip = try await PocketCallSpeaker.completePhrase(frames) { $0 }
        try await producer.value
        XCTAssertEqual(clip, [0, 0.25, 0.5, -0.5])
    }

    func testFailedPersonalPhraseDiscardsPartialAudio() async {
        let (frames, feed) = AsyncThrowingStream<[Float], Error>.makeStream()
        feed.yield(Array(repeating: 0.25, count: 4_000))
        feed.finish(throwing: TestVoiceError.unavailable)
        do {
            _ = try await PocketCallSpeaker.completePhrase(frames) { $0 }
            XCTFail("A partial phrase must never reach playback")
        } catch TestVoiceError.unavailable {
        } catch {
            XCTFail("Unexpected failure: \(error)")
        }
    }

    func testInterruptedRenderCannotClearNextVoiceStatus() {
        let preference = CallVoicePreference(defaults: defaults(), engines: TestVoiceEngines())
        let old = preference.beginPersonalRender()
        preference.cancelRecovery()
        XCTAssertFalse(preference.renderingPersonal)
        let new = preference.beginPersonalRender()
        preference.endPersonalRender(old)
        XCTAssertTrue(preference.renderingPersonal)
        preference.endPersonalRender(new)
        XCTAssertFalse(preference.renderingPersonal)
    }

    func testSilentAndNonfinitePhrasesNeverReachPlayback() async {
        for samples: [Float] in [[0, 0], [0.5, .nan], [0.5, .infinity]] {
            let (frames, feed) = AsyncThrowingStream<[Float], Error>.makeStream()
            feed.yield(samples)
            feed.finish()
            do {
                _ = try await PocketCallSpeaker.completePhrase(frames) { $0 }
                XCTFail("Invalid audio accepted")
            } catch PersonalCallVoice.VoiceError.silent {
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    private func defaults() -> UserDefaults {
        let suite = "CallVoicePreferenceTests.\(UUID().uuidString)"
        return UserDefaults(suiteName: suite)!
    }

    func testRetryKeepsPersonalVoiceAndClearsFailureReason() async {
        let preference = CallVoicePreference(defaults: defaults(), engines: TestVoiceEngines())
        let waiting = Task { await preference.waitForRecovery(of: .personal, message: "Cooling down") }
        for _ in 0..<100 where preference.unavailableVoice == nil { await Task.yield() }
        guard preference.unavailableVoice != nil else { waiting.cancel(); return XCTFail("Missing recovery state") }
        XCTAssertEqual(preference.unavailableVoice, .personal)
        XCTAssertEqual(preference.recoveryMessage, "Cooling down")
        preference.retryVoice()

        let retry = await waiting.value
        XCTAssertEqual(retry, .personal)
        XCTAssertNil(preference.recoveryMessage)
        XCTAssertNil(preference.unavailableVoice)
    }

    func testDefaultAndUnknownSavedVoiceUseHeart() {
        let store = defaults()
        XCTAssertEqual(CallVoiceChoice.saved(in: store), .heart)
        store.set("unexpected_voice", forKey: CallVoiceChoice.storageKey)
        XCTAssertEqual(CallVoiceChoice.saved(in: store), .heart)
    }

    func testSpeechStatusDistinguishesCacheHitsAndCompilationFromFileTransfers() {
        let cacheHit = DownloadProgress(fractionCompleted: 0.5, phase: .downloading(completedFiles: 0, totalFiles: 0))
        let compiling = DownloadProgress(fractionCompleted: 0.5, phase: .compiling(modelName: "Encoder"))
        let transfer = DownloadProgress(fractionCompleted: 0.25, phase: .downloading(completedFiles: 1, totalFiles: 4))
        XCTAssertEqual(LocalVoiceEngines.recognitionStatus(cacheHit), "Loading speech recognition into memory…")
        XCTAssertEqual(LocalVoiceEngines.recognitionStatus(compiling), "Compiling speech recognition on this iPhone…")
        XCTAssertEqual(LocalVoiceEngines.recognitionStatus(transfer), "Downloading recognition files (1 of 4)…")
    }

    func testReadyVoiceIsSavedAndReloaded() async {
        let store = defaults()
        let engines = TestVoiceEngines()
        let preference = CallVoicePreference(defaults: store, engines: engines)

        await preference.select(.bella)

        XCTAssertEqual(preference.selected, .bella)
        XCTAssertEqual(CallVoiceChoice.saved(in: store), .bella)
        let prepared = await engines.prepared
        XCTAssertEqual(prepared, [.bella])
        XCTAssertEqual(CallVoicePreference(defaults: store, engines: engines).selected, .bella)
    }

    func testFailedPreparationKeepsOldVoiceAndCanRetry() async {
        let store = defaults()
        let engines = TestVoiceEngines()
        let preference = CallVoicePreference(defaults: store, engines: engines)
        await engines.setFailure(true)

        await preference.select(.adam)
        XCTAssertEqual(preference.selected, .heart)
        XCTAssertEqual(CallVoiceChoice.saved(in: store), .heart)
        XCTAssertEqual(preference.failedChoice, .adam)
        XCTAssertNotNil(preference.errorMessage)

        await engines.setFailure(false)
        await preference.select(.adam)
        XCTAssertEqual(preference.selected, .adam)
        XCTAssertNil(preference.errorMessage)
    }

    func testSavedChoiceAndEffectiveVoiceStaySeparate() async {
        let store = defaults()
        let preference = CallVoicePreference(defaults: store, engines: TestVoiceEngines())
        preference.reportEffective(.heart)
        await preference.select(.device)

        XCTAssertEqual(preference.selected, .device)
        XCTAssertEqual(preference.effective, .heart)
        preference.reportEffective(.device, reason: "The phone is warm.")
        XCTAssertEqual(preference.effective, .device)
        XCTAssertEqual(preference.fallbackReason, "The phone is warm.")
        preference.clearCall()
        XCTAssertNil(preference.effective)
        XCTAssertEqual(preference.selected, .device)
    }

    func testReopeningReplaysLatestProgressAndDetachesOldListener() {
        let progress = SpeechLoadProgress()
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        let first = progress.subscribe { line in lines.withLock { $0.append(line) } }
        progress.remove(first)
        progress.send("Downloading")
        let second = progress.subscribe { line in lines.withLock { $0.append(line) } }
        progress.send("Downloading")
        progress.send("Compiling")
        progress.remove(second)
        XCTAssertEqual(lines.withLock { $0 }, ["Preparing speech detection and recognition…", "Downloading", "Compiling"])
    }

    func testDeviceChoiceReleasesPendingReplyAndExpiresAtHangup() async {
        let store = defaults()
        let preference = CallVoicePreference(defaults: store, engines: TestVoiceEngines())
        preference.beginWarmup(.heart)
        let pending = Task { await preference.replyVoice(for: .heart) }
        await Task.yield()
        preference.useDeviceForCall()
        let opening = await pending.value
        preference.finishWarmup()
        let next = await preference.replyVoice(for: .heart)
        XCTAssertEqual(opening, .device)
        XCTAssertEqual(next, .device)
        XCTAssertEqual(CallVoiceChoice.saved(in: store), .heart)
        preference.clearCall()
        let redial = await preference.replyVoice(for: .heart)
        XCTAssertEqual(redial, .heart)
    }

    func testFinishingWarmupKeepsSelectedVoice() async {
        let preference = CallVoicePreference(defaults: defaults(), engines: TestVoiceEngines())
        preference.beginWarmup(.heart)
        let pending = Task { await preference.replyVoice(for: .heart) }
        await Task.yield()
        preference.finishWarmup()
        let result = await pending.value
        XCTAssertEqual(result, .heart)
        XCTAssertNil(preference.warming)
    }

    func testSettingsPreparationRetriesAndInvalidatesOnUnload() async {
        let engines = TestVoiceEngines()
        let preparation = CallPreparation(engines: engines)
        await engines.setFailure(true)
        await preparation.prepare(.bella)
        XCTAssertEqual(preparation.state, .failed)
        await engines.setFailure(false)
        await preparation.prepare(.bella)
        XCTAssertEqual(preparation.state, .ready(.bella))
        preparation.invalidate()
        XCTAssertEqual(preparation.state, .idle)
        await preparation.prepare(.device)
        XCTAssertEqual(preparation.state, .ready(.device))
        let attempts = await engines.prepared
        XCTAssertEqual(attempts, [.bella, .bella])
    }
}
