import AVFoundation
import XCTest
@testable import LuminaLog

final class VoiceCallRecorderTests: XCTestCase {

    // MARK: - VoiceAudioMeter

    func testMeterReturnsZeroForSilenceAndEmptyBuffer() {
        XCTAssertEqual(VoiceAudioMeter.normalizedLevel(for: []), 0)
        XCTAssertEqual(VoiceAudioMeter.normalizedLevel(for: [Float](repeating: 0, count: 512)), 0)
        XCTAssertEqual(VoiceAudioMeter.normalizedLevel(for: [Float](repeating: 0.0005, count: 512)), 0)
    }

    func testMeterIncreasesMonotonicallyWithAmplitude() {
        let quiet = VoiceAudioMeter.normalizedLevel(for: Self.sineWave(frequency: 440, sampleRate: 16_000, count: 1024, amplitude: 0.02))
        let medium = VoiceAudioMeter.normalizedLevel(for: Self.sineWave(frequency: 440, sampleRate: 16_000, count: 1024, amplitude: 0.10))
        let loud = VoiceAudioMeter.normalizedLevel(for: Self.sineWave(frequency: 440, sampleRate: 16_000, count: 1024, amplitude: 0.50))

        XCTAssertGreaterThan(quiet, 0.1)
        XCTAssertGreaterThan(medium, quiet)
        XCTAssertGreaterThan(loud, medium)
        XCTAssertLessThanOrEqual(loud, 1.0)
    }

    // MARK: - Resampling & soft mixing

    func testResampleLinear16kTo24kProducesExpectedFrameCount() {
        let input = Self.sineWave(frequency: 440, sampleRate: 16_000, count: 16_000, amplitude: 0.5)
        let output = VoiceCallRecorder.resampleLinear(input, from: 16_000, to: 24_000)
        XCTAssertEqual(output.count, 24_000)
    }

    func testSoftMixPreventsClippingOnOverlap() {
        XCTAssertEqual(VoiceCallRecorder.softMix(0.3, 0.4), 0.7, accuracy: 0.0001)
        let peak = VoiceCallRecorder.softMix(0.9, 0.9)
        XCTAssertGreaterThan(peak, 0.9)
        XCTAssertLessThan(peak, 1.0)
        let negPeak = VoiceCallRecorder.softMix(-0.9, -0.9)
        XCTAssertLessThan(negPeak, -0.9)
        XCTAssertGreaterThan(negPeak, -1.0)
    }

    // MARK: - Dual-track recording and combine

    func testRecorderCombinesUserAndAssistantTracksIntoOneM4AFile() async throws {
        let recorder = VoiceCallRecorder(callId: "test-combine")
        recorder.start()

        // First 0.5s: user speaks (16 kHz), assistant is silent (24 kHz).
        let userSpeech = Self.sineWave(frequency: 330, sampleRate: 16_000, count: 8_000, amplitude: 0.4)
        let userSilence = [Float](repeating: 0, count: 8_000)
        let assistantSilence = [Float](repeating: 0, count: 12_000)
        let assistantSpeech = Self.sineWave(frequency: 660, sampleRate: 24_000, count: 12_000, amplitude: 0.4)

        recorder.appendUser(userSpeech, sampleRate: 16_000)
        recorder.appendUser(userSilence, sampleRate: 16_000)
        recorder.appendAssistant(assistantSilence, sampleRate: 24_000)
        recorder.appendAssistant(assistantSpeech, sampleRate: 24_000)

        let recording = await recorder.finalize()
        let unwrapped = try XCTUnwrap(recording, "Expected a combined recording")
        defer {
            try? FileManager.default.removeItem(at: unwrapped.fileURL.deletingLastPathComponent())
        }

        XCTAssertEqual(unwrapped.fileURL.pathExtension, "m4a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unwrapped.fileURL.path))
        XCTAssertEqual(unwrapped.durationSeconds, 1.0, accuracy: 0.05)

        // Intermediate track files must be cleaned up after combine.
        let folder = unwrapped.fileURL.deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("user.caf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("assistant.caf").path))

        // Decode the combined .m4a and verify both halves carry real audio energy.
        let file = try AVAudioFile(forReading: unwrapped.fileURL)
        let totalFrames = Int(file.length)
        XCTAssertGreaterThan(totalFrames, 20_000)

        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: file.fileFormat.sampleRate, channels: 1, interleaved: false)!
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        let decoded = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))

        let mid = decoded.count / 2
        let firstHalfLevel = VoiceAudioMeter.normalizedLevel(for: Array(decoded[1000..<mid - 1000]))
        let secondHalfLevel = VoiceAudioMeter.normalizedLevel(for: Array(decoded[mid + 1000..<decoded.count - 1000]))
        XCTAssertGreaterThan(firstHalfLevel, 0.3, "Combined audio should include user speech in first half")
        XCTAssertGreaterThan(secondHalfLevel, 0.3, "Combined audio should include assistant speech in second half")
    }

    func testRecorderReturnsNilWhenNoAudioWasCaptured() async {
        let recorder = VoiceCallRecorder(callId: "test-empty")
        recorder.start()
        let recording = await recorder.finalize()
        XCTAssertNil(recording)
    }

    // MARK: - ViewModel live audio levels

    @MainActor
    func testViewModelIngestsLiveAudioLevelsAndRespectsMute() {
        let repo = MockChatRepository()
        let vm = VoiceCallViewModel(
            voice: MockVoiceCallService(chats: repo),
            chats: repo,
            credits: MockCreditService()
        )
        vm.disableStartForPreviews()

        vm.ingestAudioLevels(VoiceAudioLevels(mic: 0.8, playback: 0.0))
        XCTAssertGreaterThan(vm.audioLevel, 0.4)
        XCTAssertEqual(vm.audioLevels.count, VoiceCallViewModel.audioLevelSampleCount)
        XCTAssertEqual(vm.audioLevels.last, vm.audioLevel)

        vm.toggleMute()
        XCTAssertTrue(vm.isMuted)
        for _ in 0..<25 {
            vm.ingestAudioLevels(VoiceAudioLevels(mic: 0.9, playback: 0.0))
        }
        XCTAssertEqual(vm.audioLevel, 0, accuracy: 0.01)

        // Assistant playback still visualizes even when mic is muted.
        let assistantWave = Array(repeating: Float(0.6), count: VoiceAudioMeter.defaultWaveformPoints)
        vm.ingestAudioLevels(VoiceAudioLevels(mic: 0.9, playback: 0.85, playbackWaveform: assistantWave))
        XCTAssertGreaterThan(vm.audioLevel, 0.4)
        XCTAssertEqual(vm.activeWaveformSource, .assistant)
        XCTAssertGreaterThan(vm.waveformSamples[0], 0.3)
    }

    func testDownsampleWaveformSilenceIsFlatAndSpeechPreservesSign() {
        let silence = [Float](repeating: 0.0005, count: 1024)
        let flat = VoiceAudioMeter.downsampleWaveform(for: silence)
        XCTAssertEqual(flat.count, VoiceAudioMeter.defaultWaveformPoints)
        XCTAssertTrue(flat.allSatisfy { $0 == 0 })

        let tone = Self.sineWave(frequency: 220, sampleRate: 16_000, count: 2048, amplitude: 0.3)
        let wave = VoiceAudioMeter.downsampleWaveform(for: tone)
        XCTAssertEqual(wave.count, VoiceAudioMeter.defaultWaveformPoints)
        XCTAssertTrue(wave.contains(where: { $0 > 0.3 }))
        XCTAssertTrue(wave.contains(where: { $0 < -0.3 }))
    }

    func testSanitizeForSpeechStripsMarkdownAndRejectsPunctuationOnly() {
        XCTAssertEqual(VoiceTurnText.sanitizeForSpeech("**Hello** _world_ `code`"), "Hello _world_ code")
        XCTAssertEqual(VoiceTurnText.sanitizeForSpeech("... ???"), "")
        XCTAssertEqual(VoiceTurnText.sanitizeForSpeech("### Heading\nNext line"), "Heading Next line")
    }

    @MainActor
    func testResolvedGeneratedTitleReplacesDateTitleOnly() {
        let date = Date(timeIntervalSince1970: 1_796_200_000)
        let defaultTitle = date.formatted(date: .long, time: .omitted)

        XCTAssertEqual(
            EntryAIGenerator.resolvedGeneratedTitle(
                currentTitle: defaultTitle,
                createdAt: date,
                promptText: nil,
                generatedTitle: "Morning Clarity"
            ),
            "Morning Clarity"
        )
        XCTAssertEqual(
            EntryAIGenerator.resolvedGeneratedTitle(
                currentTitle: "\(defaultTitle) 2",
                createdAt: date,
                promptText: nil,
                generatedTitle: "Afternoon Walk"
            ),
            "Afternoon Walk"
        )
        XCTAssertNil(
            EntryAIGenerator.resolvedGeneratedTitle(
                currentTitle: "My Custom Title",
                createdAt: date,
                promptText: nil,
                generatedTitle: "Should Not Replace"
            )
        )
        XCTAssertNil(
            EntryAIGenerator.resolvedGeneratedTitle(
                currentTitle: defaultTitle,
                createdAt: date,
                promptText: "What gave you energy today?",
                generatedTitle: "Should Not Replace Prompt"
            )
        )
    }

    // MARK: - Detail view picks up recording after async save

    @MainActor
    func testVoiceCallDetailViewModelUpdatesWhenRecordingArrivesAsync() async throws {
        let chat = Chat(id: "call-async", userId: "u1", kind: .voice)
        let repo = MockChatRepository(chats: [chat])
        let media = MockMediaUploader()
        let vm = VoiceCallDetailViewModel(chatId: "call-async", repository: repo, media: media, importer: nil)

        await vm.start()
        XCTAssertEqual(vm.recordingState, .unavailable)

        try await repo.updateRecording(chatId: "call-async", recordingPath: "users/u1/journals/call-async/audio-1.m4a", durationSeconds: 12.5)
        // Allow the watch task to process the repository broadcast.
        for _ in 0..<20 where vm.recordingState != .ready {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(vm.recordingState, .ready)
        XCTAssertNotNil(vm.recordingURL)
    }

    // MARK: - Helpers

    private static func sineWave(frequency: Double, sampleRate: Double, count: Int, amplitude: Float) -> [Float] {
        (0..<count).map { i in
            amplitude * sin(Float(2.0 * Double.pi * frequency * Double(i) / sampleRate))
        }
    }
}
