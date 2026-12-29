import AVFoundation
import Foundation
import os

/// Captures microphone audio into a single AAC-in-CAF segment file using
/// `AVAudioEngine`. Each buffer write hits disk, so a crash leaves a CAF that is
/// still readable up to the last written buffer (unlike an unstopped `.m4a`).
/// One instance records one segment at a time; `RecordingSession` drives the
/// begin/end lifecycle across segments.
@MainActor
protocol SegmentRecording: AnyObject {
    var currentSegmentTime: TimeInterval { get }
    var levels: [CGFloat] { get }
    var isActive: Bool { get }
    var captureFailure: String? { get }
    func recoverSilentStart()
    /// Requests mic permission (first call), activates the audio session, and
    /// starts writing a new segment to `url`. Throws `SegmentRecorderError`.
    func begin(url: URL) async throws
    /// Stops the current segment and returns its file URL (nil if not active).
    func end() -> URL?
    /// Deactivates the shared audio session (call when pausing/stopping fully).
    func deactivateSession()
}

enum SegmentRecorderError: Error { case permissionDenied, sessionFailed, fileError }

// Keep health independent of display cadence. A quiet room still produces
// nonzero samples. Only digital zero or missing writes trip the watchdog.
struct CaptureSignal {
    var lastSignal = ProcessInfo.processInfo.systemUptime
    var frames: Int64 = 0
    var hasSignal = false
    var writeFailed = false
    var attemptedRestart = false

    mutating func needsRestart(at now: TimeInterval) -> Bool {
        guard !hasSignal, !writeFailed, !attemptedRestart, now - lastSignal >= 1 else { return false }
        attemptedRestart = true
        return true
    }
    var levels: [CGFloat] = []

    mutating func accept(_ peaks: [CGFloat], frames count: Int, now: TimeInterval) {
        frames += Int64(count)
        if peaks.contains(where: { $0 != 0 }) {
            hasSignal = true
            lastSignal = now
        }
        levels.append(contentsOf: peaks)
        if levels.count > 1024 { levels.removeFirst(levels.count - 1024) }
    }

    func failure(at now: TimeInterval) -> String? {
        if writeFailed { return "Audio couldn’t be written. Check available storage and try again." }
        if now - lastSignal >= 3 { return "No microphone signal. Check your microphone and try recording again." }
        return nil
    }

    // Signed extrema in short windows retain transients hidden by an RMS meter.
    static func envelope(_ samples: UnsafeBufferPointer<Float>) -> [CGFloat] {
        var result: [CGFloat] = []
        result.reserveCapacity(2 * (samples.count / 128 + 1))
        for start in stride(from: 0, to: samples.count, by: 128) {
            var low: Float = 0, high: Float = 0
            for value in samples[start..<min(start + 128, samples.count)] where value.isFinite {
                low = min(low, value)
                high = max(high, value)
            }
            result.append(CGFloat(low))
            result.append(CGFloat(high))
        }
        return result
    }
}

@MainActor
final class SegmentRecorder: NSObject, SegmentRecording {

    static let meterFloorDB: Float = -50

    private var engine = AVAudioEngine()
    private var file: AVAudioFile?
    private var segmentURL: URL?
    private var signal = OSAllocatedUnfairLock(initialState: CaptureSignal())
    private var sampleRate: Double = 44_100

    var levels: [CGFloat] { signal.withLock { $0.levels } }
    var captureFailure: String? {
        signal.withLock { $0.failure(at: ProcessInfo.processInfo.systemUptime) }
    }
    // Restart once while the input has delivered no usable samples. Keep
    // the same file and deadline, and never interrupt an established signal.
    func recoverSilentStart() {
        let now = ProcessInfo.processInfo.systemUptime
        guard isActive, signal.withLock({ $0.needsRestart(at: now) }) else { return }
        engine.stop()
        do {
            try engine.start()
        } catch {
            Self.logger.error("Microphone restart failed")
        }
    }

    private static let logger = Logger(subsystem: "LuminaLog", category: "SegmentRecorder")

    var isActive: Bool { file != nil }

    var currentSegmentTime: TimeInterval {
        sampleRate > 0 ? Double(signal.withLock { $0.frames }) / sampleRate : 0
    }

    /// Maps an `averagePower` dBFS reading to 0...1 (floor at `meterFloorDB`).
    static func normalize(power: Float) -> CGFloat {
        let clamped = max(meterFloorDB, min(0, power))
        return CGFloat((clamped - meterFloorDB) / -meterFloorDB)
    }

    func begin(url: URL) async throws {
        // DIAGNOSTIC (temporary): times each step of the start-recording path so
        // we can see, from a real device log, which call is responsible for the
        // ~30s lag some users see on the first recording after launch. Remove
        // once the slow step is identified.
        let t0 = CFAbsoluteTimeGetCurrent()
        func mark(_ label: String) {
            let dt = CFAbsoluteTimeGetCurrent() - t0
            Self.logger.notice("[begin] \(label, privacy: .public): +\(dt, format: .fixed(precision: 2), privacy: .public)s")
        }

        mark("start")
        guard await AVAudioApplication.requestRecordPermission() else {
            throw SegmentRecorderError.permissionDenied
        }
        mark("requestRecordPermission done")

        let session = AVAudioSession.sharedInstance()
        do {
            #if os(visionOS)
            try session.setCategory(.playAndRecord)
            #else
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            #endif
            mark("setCategory done")
            try session.setActive(true)
            mark("setActive(true) done")
        } catch {
            throw SegmentRecorderError.sessionFailed
        }

        if #available(visionOS 26, *), AVAudioApplication.shared.isInputMuted {
            throw SegmentRecorderError.sessionFailed
        }
        guard !session.currentRoute.inputs.isEmpty else {
            throw SegmentRecorderError.sessionFailed
        }
        engine = AVAudioEngine()
        let input = engine.inputNode
        mark("inputNode accessed")
        let format = input.outputFormat(forBus: 0)
        mark("inputFormat read")
        guard format.sampleRate > 0, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
            throw SegmentRecorderError.sessionFailed
        }
        sampleRate = format.sampleRate
        signal = OSAllocatedUnfairLock(initialState: CaptureSignal())

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        let audioFile: AVAudioFile
        do {
            // Writing with the input's own processing format avoids a converter.
            audioFile = try AVAudioFile(forWriting: url, settings: settings,
                                        commonFormat: format.commonFormat,
                                        interleaved: format.isInterleaved)
            mark("AVAudioFile created")
        } catch {
            throw SegmentRecorderError.fileError
        }

        let meter = signal
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            do {
                try audioFile.write(from: buffer)
            } catch {
                meter.withLock { $0.writeFailed = true }
                return
            }
            let count = Int(buffer.frameLength)
            var peaks = CaptureSignal.envelope(UnsafeBufferPointer(start: channels[0], count: count))
            for channel in 1..<Int(buffer.format.channelCount) {
                let other = CaptureSignal.envelope(UnsafeBufferPointer(start: channels[channel], count: count))
                for i in peaks.indices where abs(other[i]) > abs(peaks[i]) { peaks[i] = other[i] }
            }
            let now = ProcessInfo.processInfo.systemUptime
            meter.withLock { [peaks] in $0.accept(peaks, frames: count, now: now) }
        }
        mark("tap installed")

        engine.prepare()
        mark("engine.prepare() done")
        do {
            try engine.start()
            let started = ProcessInfo.processInfo.systemUptime
            meter.withLock { $0.lastSignal = started }
            mark("engine.start() done")
        } catch {
            input.removeTap(onBus: 0)
            throw SegmentRecorderError.sessionFailed
        }
        self.file = audioFile
        self.segmentURL = url
    }

    func end() -> URL? {
        guard file != nil, let url = segmentURL else { return nil }
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        file = nil                 // closing the AVAudioFile finalizes the CAF
        segmentURL = nil
        guard signal.withLock({ $0.hasSignal }) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }

    func deactivateSession() {
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }

}
