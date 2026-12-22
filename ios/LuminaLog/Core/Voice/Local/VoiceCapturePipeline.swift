import Foundation

/// Scores one 256 ms frame of 16 kHz mono audio for speech. `SileroFrameClassifier`
/// is the real one; tests script probabilities.
protocol VoiceFrameClassifying: Sendable {
    /// Speech probability in 0...1 for `frame` (exactly `VoiceCapturePipeline.frameSize` samples).
    func probability(for frame: [Float]) async throws -> Float
    /// Drop recurrent state (new call, unmute).
    func reset() async
}

enum VoiceCaptureEvent: Equatable {
    case speechStarted
    case tentativeEnd([Float])
    case speechResumed
    /// The user has been talking long enough to count as deliberate speech.
    case sustainedSpeech
    /// A finished utterance, 16 kHz mono, with a short lead-in and little trailing silence.
    case utterance(samples: [Float], voicedFrames: Int, peakSpeech: Float)
}

/// Microphone samples in, turn-taking events out. Owns the audio buffers; the
/// timing rules live in `VoiceTurnDetector`.
actor VoiceCapturePipeline {

    /// Silero's unified model scores 4096-sample (256 ms) frames at 16 kHz.
    static let frameSize = 4096
    static let sampleRate = 16_000

    private let classifier: VoiceFrameClassifying
    private var detector: VoiceTurnDetector
    private var pending: [Float] = []
    /// The frame before speech began, so the first syllable is not clipped.
    private var preRoll: [Float] = []
    private var utterance: [Float] = []
    private var confirmedTurn = false
    private var peakSpeech: Float = 0
    private var muted = false
    private let smartTurn: SmartTurn?
    private var pauseTask: Task<Void, Never>?
    private var completion: Float?
    private var resetGeneration = 0

    private func cancelPause() {
        pauseTask?.cancel()
        pauseTask = nil
        completion = nil
    }

    private func acceptScore(_ score: Float?) {
        guard !Task.isCancelled else { return }
        completion = score
    }

    private func scorePause() {
        guard let smartTurn else { return }
        cancelPause()
        let tail = Array(utterance.suffix(8 * Self.sampleRate))
        // Never stall microphone ingestion waiting for a download or prediction.
        pauseTask = Task { [weak self] in
            let score = try? await smartTurn.completion(tail)
            await self?.acceptScore(score)
        }
    }

    init(classifier: VoiceFrameClassifying, config: VoiceTurnDetector.Config = .default, smartTurn: SmartTurn? = nil) {
        self.smartTurn = smartTurn
        self.classifier = classifier
        self.detector = VoiceTurnDetector(config: config)
    }

    func setMuted(_ muted: Bool) async {
        self.muted = muted
        if muted { await reset() }
    }

    func reset() async {
        resetGeneration += 1
        cancelPause()
        pending.removeAll(keepingCapacity: true)
        preRoll.removeAll(keepingCapacity: true)
        utterance.removeAll(keepingCapacity: true)
        confirmedTurn = false
        detector.reset()
        await classifier.reset()
    }

    /// Feed any number of 16 kHz mono samples; returns the events they produced.
    func ingest(_ samples: [Float]) async -> [VoiceCaptureEvent] {
        guard !muted else { return [] }
        let generation = resetGeneration
        pending.append(contentsOf: samples)
        var events: [VoiceCaptureEvent] = []

        while pending.count >= Self.frameSize {
            let frame = Array(pending.prefix(Self.frameSize))
            pending.removeFirst(Self.frameSize)

            // A classifier error must not stall the call: treat the frame as silence.
            let probability = (try? await classifier.probability(for: frame)) ?? 0
            guard !muted, generation == resetGeneration else { return [] }
            let wasInSpeech = detector.isInSpeech
            let wasPaused = detector.silenceRun > 0
            // Mean square of the existing 256 ms frame. Avoid log conversion and
            // retain no additional microphone data for the quiet-tail check.
            let power = frame.reduce(Float.zero) { $0 + $1 * $1 } / Float(frame.count)
            let detected = detector.ingest(probability: probability, completion: completion, power: power)

            if wasInSpeech || detected.contains(.started) {
                if !wasInSpeech {
                    utterance = preRoll
                    peakSpeech = probability
                } else {
                    peakSpeech = max(peakSpeech, probability)
                }
                utterance.append(contentsOf: frame)
            }
            preRoll = frame

            // Final trimming retains exactly the first quiet frame. A resumed
            // syllable invalidates that prefix, including low-energy speech.
            if confirmedTurn && detector.isInSpeech {
                if detector.silenceRun == 1 {
                    scorePause()
                    events.append(.tentativeEnd(utterance))
                } else if wasPaused && detector.silenceRun == 0 {
                    cancelPause()
                    events.append(.speechResumed)
                }
            }

            for event in detected {
                switch event {
                case .started:
                    break
                case .confirmed:
                    confirmedTurn = true
                    events.append(.speechStarted)
                case .sustained:
                    events.append(.sustainedSpeech)
                case .ended(let voicedFrames, let trailingSilenceFrames):
                    cancelPause()
                    // Keep one frame of trailing silence; the rest only slows STT down.
                    let trailing = max(0, trailingSilenceFrames - 1) * Self.frameSize
                    let kept = utterance.count > trailing ? Array(utterance.dropLast(trailing)) : utterance
                    // Reject isolated VAD hits before transcription. A one-frame
                    // noise clip is especially prone to invented one-word text.
                    if confirmedTurn {
                        events.append(.utterance(samples: kept, voicedFrames: voicedFrames, peakSpeech: peakSpeech))
                    }
                    confirmedTurn = false
                    utterance.removeAll(keepingCapacity: true)
                }
            }
        }
        return events
    }
}
