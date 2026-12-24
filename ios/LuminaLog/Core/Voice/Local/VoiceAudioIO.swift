import AVFoundation
import Foundation
import OSLog

/// Microphone in, speaker out, for a local voice call.
///
/// One `AVAudioEngine` with Apple's voice processing enabled on the input node,
/// which gives echo cancellation, gain control and noise suppression: the
/// microphone does not hear the assistant's own voice, so the user can interrupt
/// it on speakerphone. Capture is delivered as 16 kHz mono Float32 (what the VAD
/// and speech-to-text models take); playback takes 24 kHz mono Float32 (what the
/// text-to-speech models produce).
protocol VoiceCallAudio: AnyObject, Sendable {
    var onInterruption: (@Sendable () -> Void)? { get set }
    var onUserAudio: (@Sendable ([Float]) -> Void)? { get set }
    var onAssistantAudio: (@Sendable ([Float]) -> Void)? { get set }
    var onAudioLevels: (@Sendable (VoiceAudioLevels) -> Void)? { get set }
    func microphone() -> AsyncStream<[Float]>
    func start() throws
    func stop()
    func setMuted(_ muted: Bool)
    @MainActor func play(_ samples: [Float], onStart: () -> Void) async -> Bool
    @MainActor func playStream(_ first: [Float], remaining: AsyncThrowingStream<[Float], Error>,
                               onStart: () -> Void) async -> Bool
    func stopPlayback()
}

extension VoiceCallAudio {
    @MainActor func playStream(_ first: [Float], remaining: AsyncThrowingStream<[Float], Error>,
                               onStart: () -> Void) async -> Bool {
        var samples = first
        do {
            for try await next in remaining { samples += next }
            return await play(samples, onStart: onStart)
        } catch { return false }
    }
}

final class VoiceAudioIO: VoiceCallAudio, @unchecked Sendable {

    static let captureSampleRate: Double = 16_000
    static let playbackSampleRate: Double = 24_000

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "voice-audio")

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let captureFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: VoiceAudioIO.captureSampleRate, channels: 1, interleaved: false
    )!
    private let playbackFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: VoiceAudioIO.playbackSampleRate, channels: 1, interleaved: false
    )!

    private let lock = NSLock()
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var converter: AVAudioConverter?
    private var playbackConverter: AVAudioConverter?
    private var observers: [NSObjectProtocol] = []
    private var running = false
    private var attached = false
    private var muted = false
    private var playbackConfigGeneration = 0
    private var pendingOutput: AsyncStream<Void>.Continuation?
    private var playbackStop = 0
    private var latestMicLevel: Float = 0
    private var latestPlaybackLevel: Float = 0
    private var latestMicWaveform: [Float] = []
    private var latestPlaybackWaveform: [Float] = []
    private var lastMeterEmitTime: CFAbsoluteTime = 0

    /// Called (on an arbitrary queue) when the system takes the audio session
    /// away, for example an incoming phone call.
    var onInterruption: (@Sendable () -> Void)?

    /// Called (on the audio tap queue) with each 16 kHz mono microphone chunk.
    var onUserAudio: (@Sendable ([Float]) -> Void)?

    /// Called (on the audio tap queue) with each 24 kHz mono assistant playback chunk.
    var onAssistantAudio: (@Sendable ([Float]) -> Void)?

    /// Called at up to ~30 Hz with real-time normalized mic and playback levels.
    var onAudioLevels: (@Sendable (VoiceAudioLevels) -> Void)?

    /// 16 kHz mono microphone chunks. Call once per `start()`.
    func microphone() -> AsyncStream<[Float]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }
    }

    func start() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        // `.voiceChat` selects the voice-processing route and allows Bluetooth
        // headsets; default to speaker until proximity/earpiece routing overrides it.
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .allowBluetoothA2DP])
        try session.setActive(true)
        try session.overrideOutputAudioPort(.speaker)
        #endif

        // Must be set before the engine starts and before formats are read.
        try engine.inputNode.setVoiceProcessingEnabled(true)

        if !attached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
            attached = true
        }
        try installTapAndStart()
        running = true

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // A route change (headphones in or out) stops the engine and can change
            // the input format: rebuild the tap and converter, then restart.
            guard let self, self.running else { return }
            Self.logger.log("audio configuration changed, restarting engine")
            self.lock.lock()
            self.playbackConfigGeneration += 1
            self.lock.unlock()
            do { try self.installTapAndStart() } catch {
                Self.logger.error("engine restart failed: \(error.localizedDescription, privacy: .public)")
                self.onInterruption?()
            }
        })
        #if os(iOS)
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: nil
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.onInterruption?()
        })
        #endif
    }

    func stop() {
        running = false
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        engine.inputNode.removeTap(onBus: 0)
        engine.mainMixerNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        lock.lock()
        continuation?.finish()
        continuation = nil
        converter = nil
        playbackConverter = nil
        latestMicLevel = 0
        latestPlaybackLevel = 0
        latestMicWaveform = []
        latestPlaybackWaveform = []
        lock.unlock()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func setMuted(_ muted: Bool) {
        lock.lock()
        self.muted = muted
        if muted {
            latestMicLevel = 0
            latestMicWaveform = []
        }
        let levels = VoiceAudioLevels(
            mic: muted ? 0 : latestMicLevel,
            playback: latestPlaybackLevel,
            micWaveform: muted ? [] : latestMicWaveform,
            playbackWaveform: latestPlaybackWaveform
        )
        lock.unlock()
        engine.inputNode.isVoiceProcessingInputMuted = muted
        onAudioLevels?(levels)
    }

    private func currentPlaybackConfigGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return playbackConfigGeneration
    }

    private func monitorOutput(_ signal: AsyncStream<Void>.Continuation?) {
        lock.lock()
        pendingOutput = signal
        lock.unlock()
    }

    /// Queue the first buffer before starting the player. A player completion
    /// can also mean the engine stopped. Confirm output at the mixer instead.
    @MainActor func play(_ samples: [Float], onStart: () -> Void) async -> Bool {
        guard running, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return false }
        samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: samples.count)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let stop = playbackStop
        var announced = false
        for _ in 0..<2 {
            guard running, !Task.isCancelled, playbackStop == stop else { return false }
            let config = currentPlaybackConfigGeneration()
            if !engine.isRunning {
                do { try engine.start() } catch { return false }
            }
            let (output, signal) = AsyncStream<Void>.makeStream()
            monitorOutput(signal)
            player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { _ in
                signal.finish()
            }
            if !player.isPlaying { player.play() }
            var rendered = false
            for await _ in output {
                guard running, !Task.isCancelled, playbackStop == stop else { break }
                rendered = true
                if !announced {
                    announced = true
                    onStart()
                }
            }
            monitorOutput(nil)
            guard running, !Task.isCancelled, playbackStop == stop else { return false }
            if rendered && config == currentPlaybackConfigGeneration() { return true }
            Self.logger.notice("Playback interrupted or silent, resetting player")
            player.stop()
        }
        return false
    }

    // Queue each frame as it arrives. Waiting for dataPlayedBack between
    // frames would introduce a gap at every 80 ms boundary.
    @MainActor func playStream(_ first: [Float], remaining: AsyncThrowingStream<[Float], Error>,
                               onStart: () -> Void) async -> Bool {
        guard running, !Task.isCancelled else { return false }
        let stop = playbackStop
        if !engine.isRunning {
            do { try engine.start() } catch { return false }
        }
        let config = currentPlaybackConfigGeneration()
        let (output, signal) = AsyncStream<Void>.makeStream()
        monitorOutput(signal)
        let pump = Task { @MainActor in
            defer { signal.finish() }
            do {
                guard self.running, !Task.isCancelled, stop == self.playbackStop,
                      config == self.currentPlaybackConfigGeneration() else { return false }
                var last = try self.queueFrame(first)
                if !self.player.isPlaying { self.player.play() }
                for try await samples in remaining {
                    guard self.running, !Task.isCancelled, stop == self.playbackStop,
                          config == self.currentPlaybackConfigGeneration() else { return false }
                    last = try self.queueFrame(samples)
                }
                // All prior buffers play in order on the same player node.
                for await _ in last {}
                return !Task.isCancelled
            } catch { return false }
        }
        defer {
            pump.cancel()
            if stop == playbackStop { monitorOutput(nil) }
        }
        var announced = false
        for await _ in output {
            guard running, !Task.isCancelled, stop == playbackStop else { return false }
            if !announced {
                announced = true
                onStart()
            }
        }
        guard !Task.isCancelled, stop == playbackStop, running else { return false }
        let complete = await pump.value
        return announced && complete && config == currentPlaybackConfigGeneration()
    }

    @MainActor private func queueFrame(_ samples: [Float]) throws -> AsyncStream<Void> {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { throw LocalSpeechError.synthesisFailed }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let (played, completion) = AsyncStream<Void>.makeStream()
        player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { _ in
            completion.finish()
        }
        return played
    }

    /// Cuts the assistant off mid-sentence. Pending `play` calls return at once.
    func stopPlayback() {
        guard running else { return }
        playbackStop += 1
        player.stop()
        lock.lock()
        latestPlaybackLevel = 0
        latestPlaybackWaveform = []
        let levels = VoiceAudioLevels(
            mic: muted ? 0 : latestMicLevel,
            playback: 0,
            micWaveform: muted ? [] : latestMicWaveform,
            playbackWaveform: []
        )
        lock.unlock()
        onAudioLevels?(levels)
    }

    // MARK: - Capture

    private func installTapAndStart() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let converter = AVAudioConverter(from: inputFormat, to: captureFormat) else {
            throw VoiceCallError.callConfigFailed("The microphone isn't available.")
        }
        // Voice processing can expose several input channels; the first is the
        // echo-cancelled voice.
        if inputFormat.channelCount > 1 { converter.channelMap = [0] }
        lock.lock()
        self.converter = converter
        lock.unlock()

        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            self?.deliver(buffer)
        }

        let mixer = engine.mainMixerNode
        mixer.removeTap(onBus: 0)
        let mixerFormat = mixer.outputFormat(forBus: 0)
        if mixerFormat.sampleRate > 0, mixerFormat.channelCount > 0,
           let playbackConverter = AVAudioConverter(from: mixerFormat, to: playbackFormat) {
            if mixerFormat.channelCount > 1 { playbackConverter.channelMap = [0] }
            lock.lock()
            self.playbackConverter = playbackConverter
            lock.unlock()
            mixer.installTap(onBus: 0, bufferSize: 1024, format: mixerFormat) { [weak self] buffer, _ in
                self?.deliverPlayback(buffer)
            }
        }

        engine.prepare()
        try engine.start()
    }

    private func deliver(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let converter = self.converter
        let continuation = self.continuation
        let isMuted = self.muted
        lock.unlock()
        guard let converter, let continuation, buffer.frameLength > 0 else { return }

        let ratio = captureFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: captureFormat, frameCapacity: capacity) else { return }

        var consumed = false
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard conversionError == nil, output.frameLength > 0, let channel = output.floatChannelData?[0] else { return }
        let pointer = UnsafeBufferPointer(start: channel, count: Int(output.frameLength))
        let samples = Array(pointer)
        let micLevel = isMuted ? 0 : VoiceAudioMeter.normalizedLevel(for: pointer)
        let micWaveform = isMuted ? [] : VoiceAudioMeter.downsampleWaveform(for: pointer)
        continuation.yield(samples)
        onUserAudio?(samples)
        updateMeter(mic: micLevel, micWaveform: micWaveform, playback: nil, playbackWaveform: nil)
    }

    private func deliverPlayback(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let converter = self.playbackConverter
        lock.unlock()
        guard let converter, buffer.frameLength > 0 else { return }

        let ratio = playbackFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: capacity) else { return }

        var consumed = false
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard conversionError == nil, output.frameLength > 0, let channel = output.floatChannelData?[0] else { return }
        let pointer = UnsafeBufferPointer(start: channel, count: Int(output.frameLength))
        let samples = Array(pointer)
        let playbackLevel = VoiceAudioMeter.normalizedLevel(for: pointer)
        let playbackWaveform = VoiceAudioMeter.downsampleWaveform(for: pointer)
        if playbackLevel > 0 {
            lock.lock()
            let signal = pendingOutput
            pendingOutput = nil
            lock.unlock()
            signal?.yield(())
        }
        onAssistantAudio?(samples)
        updateMeter(mic: nil, micWaveform: nil, playback: playbackLevel, playbackWaveform: playbackWaveform)
    }

    private func updateMeter(
        mic: Float?,
        micWaveform: [Float]?,
        playback: Float?,
        playbackWaveform: [Float]?
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        var toEmit: VoiceAudioLevels?
        lock.lock()
        if let mic { latestMicLevel = muted ? 0 : mic }
        if let micWaveform { latestMicWaveform = muted ? [] : micWaveform }
        if let playback { latestPlaybackLevel = playback }
        if let playbackWaveform { latestPlaybackWaveform = playbackWaveform }
        if now - lastMeterEmitTime >= 0.033 {
            lastMeterEmitTime = now
            toEmit = VoiceAudioLevels(
                mic: muted ? 0 : latestMicLevel,
                playback: latestPlaybackLevel,
                micWaveform: muted ? [] : latestMicWaveform,
                playbackWaveform: latestPlaybackWaveform
            )
        }
        lock.unlock()
        if let toEmit {
            onAudioLevels?(toEmit)
        }
    }
}
