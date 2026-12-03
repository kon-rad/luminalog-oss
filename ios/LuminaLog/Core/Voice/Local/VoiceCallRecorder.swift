import AVFoundation
import Foundation
import OSLog

/// Instantaneous normalized audio levels (0...1) and downsampled signed PCM
/// waveforms (-1...1) from the call's microphone and assistant playback streams.
struct VoiceAudioLevels: Equatable, Sendable {
    let mic: Float
    let playback: Float
    let micWaveform: [Float]
    let playbackWaveform: [Float]

    init(
        mic: Float,
        playback: Float,
        micWaveform: [Float] = [],
        playbackWaveform: [Float] = []
    ) {
        self.mic = mic
        self.playback = playback
        self.micWaveform = micWaveform
        self.playbackWaveform = playbackWaveform
    }

    static let zero = VoiceAudioLevels(mic: 0, playback: 0)
}

/// Pure perceptual loudness meter and real-time waveform downsampler for Float32 PCM buffers.
enum VoiceAudioMeter {
    /// dBFS floor mapped to 0.0 (silence / room noise).
    static let floorDB: Float = -50
    /// dBFS ceiling mapped to 1.0 (loud speech).
    static let ceilingDB: Float = -6
    /// Default number of waveform points emitted per metering frame.
    static let defaultWaveformPoints = 64

    /// Computes a normalized 0...1 perceptual loudness level from Float32 PCM samples.
    static func normalizedLevel(for samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Float = 0
        for sample in samples {
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(samples.count))
        guard rms > 1e-6 else { return 0 }
        let db = 20 * log10(rms)
        let clamped = max(floorDB, min(ceilingDB, db))
        let linear = (clamped - floorDB) / (ceilingDB - floorDB)
        return pow(linear, 0.85)
    }

    static func normalizedLevel(for samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { normalizedLevel(for: $0) }
    }

    /// Downsamples a Float32 PCM buffer into `count` signed waveform points in `-1...1`.
    /// Uses the signed peak (largest magnitude sample, preserving sign) in each bin
    /// so speech transients and voice pitch contours stay crisp, with a soft noise
    /// gate so room silence renders flat.
    static func downsampleWaveform(
        for samples: UnsafeBufferPointer<Float>,
        count: Int = defaultWaveformPoints
    ) -> [Float] {
        guard count > 0 else { return [] }
        guard !samples.isEmpty else { return Array(repeating: 0, count: count) }

        var sumSquares: Float = 0
        for sample in samples {
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(samples.count))
        // Noise gate (~-48 dBFS) keeps background hiss from jittering the line.
        guard rms >= 0.004 else { return Array(repeating: 0, count: count) }

        // Dynamic perceptual gain: boosts quiet speech while soft-limiting loud peaks.
        let gain: Float = 4.2
        var result = [Float](repeating: 0, count: count)
        let total = samples.count
        for bin in 0..<count {
            let start = (bin * total) / count
            let end = max(start + 1, ((bin + 1) * total) / count)
            let clampedEnd = min(end, total)
            var peak: Float = 0
            var peakAbs: Float = 0
            for idx in start..<clampedEnd {
                let value = samples[idx]
                let magnitude = abs(value)
                if magnitude > peakAbs {
                    peakAbs = magnitude
                    peak = value
                }
            }
            result[bin] = tanh(peak * gain)
        }
        return result
    }

    static func downsampleWaveform(for samples: [Float], count: Int = defaultWaveformPoints) -> [Float] {
        samples.withUnsafeBufferPointer { downsampleWaveform(for: $0, count: count) }
    }
}

/// Result of combining the user and assistant audio tracks at the end of a call.
struct VoiceCallRecording: Equatable, Sendable {
    let fileURL: URL
    let durationSeconds: Double
}

/// Records both sides of a local voice call (microphone user audio and
/// assistant playback audio) to disk in separate temporary tracks, then
/// combines them into a single AAC `.m4a` file when the call ends.
///
/// Disk writes run on a private serial queue so CoreAudio render/tap threads
/// are never blocked on I/O, and memory stays constant even for long calls.
final class VoiceCallRecorder: @unchecked Sendable {

    /// Canonical recording sample rate (matches Kokoro / system TTS playback).
    static let sampleRate: Double = VoiceAudioIO.playbackSampleRate

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "voice-recorder")

    private let queue = DispatchQueue(label: "com.konradgnat.luminalog.voice-recorder", qos: .utility)
    private let canonicalFormat: AVAudioFormat
    private let directory: URL
    private let userTrackURL: URL
    private let assistantTrackURL: URL
    private let combinedURL: URL

    private var userFile: AVAudioFile?
    private var assistantFile: AVAudioFile?
    private var userFrames: AVAudioFramePosition = 0
    private var assistantFrames: AVAudioFramePosition = 0
    private var isOpen = false

    init(callId: String = UUID().uuidString, baseDirectory: URL = FileManager.default.temporaryDirectory) {
        self.canonicalFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 1,
            interleaved: false
        )!
        let safeId = callId.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "", options: .regularExpression)
        let folderName = "voice-call-\(safeId.isEmpty ? UUID().uuidString : safeId)-\(UUID().uuidString.prefix(8))"
        self.directory = baseDirectory.appendingPathComponent(folderName, isDirectory: true)
        self.userTrackURL = directory.appendingPathComponent("user.caf")
        self.assistantTrackURL = directory.appendingPathComponent("assistant.caf")
        self.combinedURL = directory.appendingPathComponent("call.m4a")
    }

    /// Opens the two temporary track files on disk.
    func start() {
        queue.async { [self] in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let settings = canonicalFormat.settings
                userFile = try AVAudioFile(
                    forWriting: userTrackURL,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                assistantFile = try AVAudioFile(
                    forWriting: assistantTrackURL,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                userFrames = 0
                assistantFrames = 0
                isOpen = true
            } catch {
                Self.logger.error("failed to open call recording tracks: \(error.localizedDescription, privacy: .public)")
                isOpen = false
            }
        }
    }

    /// Appends echo-cancelled microphone samples (captured at `sampleRate`, default 16 kHz).
    func appendUser(_ samples: [Float], sampleRate: Double = VoiceAudioIO.captureSampleRate) {
        guard !samples.isEmpty else { return }
        queue.async { [self] in
            guard isOpen, let file = userFile else { return }
            let resampled = Self.resampleLinear(samples, from: sampleRate, to: Self.sampleRate)
            guard let count = Self.write(resampled, to: file, format: canonicalFormat) else { return }
            userFrames += count
        }
    }

    /// Appends assistant playback samples (captured at `sampleRate`, default 24 kHz).
    func appendAssistant(_ samples: [Float], sampleRate: Double = VoiceAudioIO.playbackSampleRate) {
        guard !samples.isEmpty else { return }
        queue.async { [self] in
            guard isOpen, let file = assistantFile else { return }
            let resampled = sampleRate == Self.sampleRate
                ? samples
                : Self.resampleLinear(samples, from: sampleRate, to: Self.sampleRate)
            guard let count = Self.write(resampled, to: file, format: canonicalFormat) else { return }
            assistantFrames += count
        }
    }

    /// Closes both tracks, mixes them into one `.m4a` file, and deletes the
    /// intermediate track files. Returns `nil` if no audio was captured.
    func finalize() async -> VoiceCallRecording? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let result = finishAndCombineOnQueue()
                continuation.resume(returning: result)
            }
        }
    }

    /// Aborts recording and removes all temporary files.
    func discard() {
        queue.async { [self] in
            isOpen = false
            userFile = nil
            assistantFile = nil
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: - Mixing & helpers (internal for unit tests)

    /// Linearly resamples mono Float32 PCM from `sourceRate` to `targetRate`.
    static func resampleLinear(_ samples: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        guard !samples.isEmpty, sourceRate > 0, targetRate > 0 else { return [] }
        if abs(sourceRate - targetRate) < 1 { return samples }
        let ratio = sourceRate / targetRate
        let outCount = max(1, Int((Double(samples.count) / ratio).rounded()))
        var output = [Float](repeating: 0, count: outCount)
        let lastIndex = samples.count - 1
        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let idx = min(lastIndex, Int(srcPos))
            let next = min(lastIndex, idx + 1)
            let frac = Float(srcPos - Double(idx))
            output[i] = samples[idx] * (1 - frac) + samples[next] * frac
        }
        return output
    }

    /// Sums two mono samples with transparent unity gain for normal speech and
    /// smooth soft-limiting if both speakers overlap during barge-in.
    static func softMix(_ a: Float, _ b: Float) -> Float {
        let sum = a + b
        if abs(sum) <= 0.9 { return sum }
        return tanh(sum)
    }

    // MARK: - Private

    private static func write(_ samples: [Float], to file: AVAudioFile, format: AVAudioFormat) -> AVAudioFramePosition? {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { src in
            channel.update(from: src.baseAddress!, count: samples.count)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        do {
            try file.write(from: buffer)
            return AVAudioFramePosition(buffer.frameLength)
        } catch {
            logger.error("track write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func finishAndCombineOnQueue() -> VoiceCallRecording? {
        isOpen = false
        // Closing AVAudioFile flushes headers so readers see the complete track.
        userFile = nil
        assistantFile = nil

        defer {
            try? FileManager.default.removeItem(at: userTrackURL)
            try? FileManager.default.removeItem(at: assistantTrackURL)
        }

        let totalFrames = max(userFrames, assistantFrames)
        guard totalFrames > 0 else {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }

        do {
            let userReader = userFrames > 0 ? try AVAudioFile(forReading: userTrackURL) : nil
            let assistantReader = assistantFrames > 0 ? try AVAudioFile(forReading: assistantTrackURL) : nil

            let aacSettings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: Self.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000
            ]
            let outputFile = try AVAudioFile(
                forWriting: combinedURL,
                settings: aacSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )

            let chunkSize: AVAudioFrameCount = 4096
            guard let userBuffer = AVAudioPCMBuffer(pcmFormat: canonicalFormat, frameCapacity: chunkSize),
                  let assistantBuffer = AVAudioPCMBuffer(pcmFormat: canonicalFormat, frameCapacity: chunkSize),
                  let mixBuffer = AVAudioPCMBuffer(pcmFormat: canonicalFormat, frameCapacity: chunkSize),
                  let mixChannel = mixBuffer.floatChannelData?[0] else {
                try? FileManager.default.removeItem(at: directory)
                return nil
            }

            var writtenFrames: AVAudioFramePosition = 0
            while true {
                let userCount = Self.readChunk(from: userReader, into: userBuffer, frameCount: chunkSize)
                let assistantCount = Self.readChunk(from: assistantReader, into: assistantBuffer, frameCount: chunkSize)
                let frames = max(userCount, assistantCount)
                if frames == 0 { break }

                let userPtr = userBuffer.floatChannelData?[0]
                let assistantPtr = assistantBuffer.floatChannelData?[0]
                for i in 0..<frames {
                    let u: Float = (i < userCount && userPtr != nil) ? userPtr![i] : 0
                    let a: Float = (i < assistantCount && assistantPtr != nil) ? assistantPtr![i] : 0
                    mixChannel[i] = Self.softMix(u, a)
                }
                mixBuffer.frameLength = AVAudioFrameCount(frames)
                try outputFile.write(from: mixBuffer)
                writtenFrames += AVAudioFramePosition(frames)
            }

            guard writtenFrames > 0 else {
                try? FileManager.default.removeItem(at: directory)
                return nil
            }
            let duration = Double(writtenFrames) / Self.sampleRate
            return VoiceCallRecording(fileURL: combinedURL, durationSeconds: duration)
        } catch {
            Self.logger.error("failed to combine call recording: \(error.localizedDescription, privacy: .public)")
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
    }

    private static func readChunk(from file: AVAudioFile?, into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) -> Int {
        guard let file else { return 0 }
        let remaining = file.length - file.framePosition
        guard remaining > 0 else { return 0 }
        let toRead = AVAudioFrameCount(min(AVAudioFramePosition(frameCount), remaining))
        buffer.frameLength = 0
        do {
            try file.read(into: buffer, frameCount: toRead)
            return Int(buffer.frameLength)
        } catch {
            return 0
        }
    }
}
