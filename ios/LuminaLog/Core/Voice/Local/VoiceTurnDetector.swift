import Foundation

/// Turns a stream of per-frame speech probabilities (one per 256 ms Silero VAD
/// frame) into turn-taking events. Pure and model-free so the timing rules are
/// unit-testable; `VoiceCapturePipeline` feeds it and owns the audio.
struct VoiceTurnDetector {

    struct Config: Equatable {
        /// A frame at or above this probability opens a speech segment.
        var startThreshold: Float = 0.6
        /// Once speaking, a frame at or above this keeps the segment open
        /// (hysteresis, so a soft syllable does not count as silence).
        var endThreshold: Float = 0.35
        /// Consecutive silent frames that end the user's turn. 3 frames is about
        /// 770 ms: reflective journaling speech has long mid-thought pauses, and a
        /// premature end costs a wasted reply.
        var endSilenceFrames = 3
        /// Regular calls only. Four 256 ms frames allow a longer mid-thought pause.
        static let quietTailLimit = 4
        /// Four voiced frames (about 1 second) are required to interrupt the
        /// assistant. Brief background sounds should not cut off a reply.
        var sustainedFrames = 4
        /// A single 256 ms detection is too little audio for a reliable turn
        /// and can produce invented words in speech-to-text.
        var minimumTurnFrames = 2
        /// Hard cap on one utterance (about 60 s) so a noisy room cannot hold the
        /// turn open forever.
        var maxUtteranceFrames = 234

        static let `default` = Config()
    }

    enum Event: Equatable {
        /// Speech began on this frame.
        case started
        /// Enough consecutive speech was heard to treat the sound as a turn.
        case confirmed
        /// The segment reached `sustainedFrames` voiced frames.
        case sustained
        /// The turn ended. `voicedFrames` lets the caller drop blips;
        /// `trailingSilenceFrames` is how much of the tail is silence (0 when the
        /// length cap forced the end mid-speech).
        case ended(voicedFrames: Int, trailingSilenceFrames: Int)
    }

    private(set) var isInSpeech = false
    private var voicedFrames = 0
    private var consecutiveVoicedFrames = 0
    private var didConfirm = false
    private var didSustain = false
    private(set) var silenceRun = 0
    private var totalFrames = 0
    private var speechPower: Float = 0
    private var quietTail = 0
    private var silenceVotes = 0
    let config: Config

    init(config: Config = .default) {
        self.config = config
    }

    mutating func reset() {
        isInSpeech = false
        voicedFrames = 0
        consecutiveVoicedFrames = 0
        didConfirm = false
        didSustain = false
        silenceRun = 0
        totalFrames = 0
        speechPower = 0
        silenceVotes = 0
        quietTail = 0
    }

    mutating func ingest(probability: Float, completion: Float? = nil, power: Float? = nil) -> [Event] {
        var events: [Event] = []

        guard isInSpeech else {
            guard probability >= config.startThreshold else { return events }
            isInSpeech = true
            voicedFrames = 1
            consecutiveVoicedFrames = 1
            silenceRun = 0
            totalFrames = 1
            speechPower = power ?? 0
            events.append(.started)
            if config.minimumTurnFrames <= 1 {
                didConfirm = true
                events.append(.confirmed)
            }
            if config.sustainedFrames <= 1 {
                didSustain = true
                events.append(.sustained)
            }
            return events
        }

        totalFrames += 1
        // In regular calls, tolerate a single lower-energy, uncertain frame
        // between silent frames. Three silence votes then span at most five
        // frames. Never count or trim the uncertain audio as silence.
        if config == .default, didConfirm, let power {
            if probability < config.endThreshold {
                silenceVotes += 1
            } else if silenceRun == 0 || probability >= config.startThreshold || power >= speechPower * 0.5 {
                silenceVotes = 0
            }
        } else {
            silenceVotes = 0
        }

        // A borderline score can keep clearing the standard silence counter.
        // Only after confirmed speech, allow a sustained drop in microphone
        // power to finish a regular turn. Interviews retain their longer pause.
        if config == .default, let power {
            // A 10 dB drop corroborates weak speech scores. Override high
            // scores only below -55 dBFS and 20 dB below this speaker.
            let weak = probability < config.startThreshold && power < speechPower * 0.1
            let nearSilent = power <= 0.000003 && power <= speechPower * 0.01
            if didConfirm && (probability < config.endThreshold || weak || nearSilent) {
                quietTail += 1
            } else {
                quietTail = 0
                if probability >= config.startThreshold {
                    speechPower = 0.75 * speechPower + 0.25 * power
                }
            }
        }
        if probability >= config.endThreshold {
            silenceRun = 0
            if probability >= config.startThreshold && quietTail == 0 {
                voicedFrames += 1
                consecutiveVoicedFrames += 1
                if !didConfirm && consecutiveVoicedFrames >= config.minimumTurnFrames {
                    didConfirm = true
                    events.append(.confirmed)
                }
                if !didSustain && consecutiveVoicedFrames >= config.sustainedFrames {
                    didSustain = true
                    events.append(.sustained)
                }
            } else {
                consecutiveVoicedFrames = 0
            }
        } else {
            silenceRun += 1
            consecutiveVoicedFrames = 0
        }

        // Only a confident decision can change the normal three-frame pause.
        // Keep onset, deliberate interruptions and the maximum duration independent.
        var required = config.endSilenceFrames
        if config == .default, didConfirm, let completion {
            if completion >= 0.70 { required = 2 }
            if completion <= 0.15 { required = Config.quietTailLimit }
        }
        // Bound regular pauses to four quiet frames (1.024 s), even if Smart
        // Turn expects a continuation. Trim only classifier-confirmed silence
        // so quiet final words survive and stale tentative text is discarded.
        // Only finish on actual silence, after at least one gap. A clean
        // pause still respects Smart Turn's longer continuation window.
        let mixedPause = silenceVotes >= config.endSilenceFrames
            && silenceRun > 0 && silenceRun < silenceVotes
        if silenceRun >= required || mixedPause || quietTail >= Config.quietTailLimit
            || totalFrames >= config.maxUtteranceFrames {
            events.append(.ended(voicedFrames: voicedFrames, trailingSilenceFrames: silenceRun))
            reset()
        }
        return events
    }
}
