import XCTest
import AVFoundation
@testable import LuminaLog

/// `AudioChunkPlanner.ranges` cuts an audio timeline into upload-sized windows so
/// no single `/transcribe-clip` request exceeds the server's 25 MB body limit.
final class AudioChunkPlannerTests: XCTestCase {

    func testLongAudioExportsEveryTwoMinuteSection() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
            buffer.frameLength = 16_000
            for _ in 0..<725 { try file.write(from: buffer) }
        }
        let chunks = try await AudioTranscriptionPreparer().prepareChunks(from: url, maxChunkSeconds: 120)
        defer { chunks.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertEqual(chunks.count, 7)
        var total = 0.0
        for chunk in chunks {
            let duration = try await AVURLAsset(url: chunk).load(.duration).seconds
            XCTAssertGreaterThan(duration, 0)
            XCTAssertLessThanOrEqual(duration, 120.2)
            total += duration
        }
        XCTAssertEqual(total, 725, accuracy: 1.0)
    }

    func testEmptyForNonPositiveDuration() {
        XCTAssertEqual(AudioChunkPlanner.ranges(totalSeconds: 0, maxChunkSeconds: 600), [])
        XCTAssertEqual(AudioChunkPlanner.ranges(totalSeconds: -10, maxChunkSeconds: 600), [])
    }

    func testEmptyForNonPositiveMaxChunk() {
        XCTAssertEqual(AudioChunkPlanner.ranges(totalSeconds: 100, maxChunkSeconds: 0), [])
    }

    func testSingleRangeWhenClipFits() {
        let ranges = AudioChunkPlanner.ranges(totalSeconds: 100, maxChunkSeconds: 600)
        XCTAssertEqual(ranges, [.init(start: 0, duration: 100)])
    }

    func testSplitsWithRemainderInFinalChunk() {
        let ranges = AudioChunkPlanner.ranges(totalSeconds: 1500, maxChunkSeconds: 600)
        XCTAssertEqual(ranges, [
            .init(start: 0, duration: 600),
            .init(start: 600, duration: 600),
            .init(start: 1200, duration: 300),
        ])
    }

    func testExactMultipleHasNoSliverChunk() {
        // 1200 / 600 == 2 exactly — floating-point drift must not add a 3rd sliver.
        let ranges = AudioChunkPlanner.ranges(totalSeconds: 1200, maxChunkSeconds: 600)
        XCTAssertEqual(ranges, [
            .init(start: 0, duration: 600),
            .init(start: 600, duration: 600),
        ])
    }

    func testChunksAreContiguousAndCoverWholeDuration() {
        let total = 3725.0
        let ranges = AudioChunkPlanner.ranges(totalSeconds: total, maxChunkSeconds: 600)
        XCTAssertEqual(ranges.first?.start, 0)
        // Contiguous: each chunk starts where the previous ended.
        for (prev, next) in zip(ranges, ranges.dropFirst()) {
            XCTAssertEqual(prev.start + prev.duration, next.start, accuracy: 1e-6)
        }
        // Full coverage: the last chunk ends exactly at the total duration.
        let last = ranges.last!
        XCTAssertEqual(last.start + last.duration, total, accuracy: 1e-6)
        XCTAssertTrue(ranges.allSatisfy { $0.duration <= 600 + 1e-6 })
    }
}
