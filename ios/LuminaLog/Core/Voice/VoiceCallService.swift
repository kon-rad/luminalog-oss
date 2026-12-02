import Foundation

/// Errors surfaced by `VoiceCallService` implementations.
enum VoiceCallError: LocalizedError {
    /// Voice calls are not available in this build.
    case sdkNotIntegrated
    /// The proxy refused to issue a per-call configuration.
    case callConfigFailed(String)
    /// Voice is unavailable for a zero-knowledge account: the voice path still
    /// decrypts server-side (1c-E not built), so it can't run once the server holds
    /// no key. Gated off rather than 500-ing mid-call.
    case unavailableInPrivateMode
    /// The user has not granted microphone access. Without it the assistant would
    /// greet and then never hear a word, so the user just sees a companion that
    /// never responds. Fail loudly and early instead (ADR-0110).
    case microphonePermissionDenied

    var errorDescription: String? {
        switch self {
        case .sdkNotIntegrated:
            return "Voice calls aren't available yet in this build."
        case .callConfigFailed(let message):
            return "The call couldn't be set up: \(message)"
        case .unavailableInPrivateMode:
            return "Voice journaling isn't available yet in private (zero-knowledge) mode."
        case .microphonePermissionDenied:
            return "Argo needs microphone access for voice calls. Enable it in Settings › Argo › Microphone, then try again."
        }
    }
}

/// One state-change or transcript event during a voice call.
///
/// In production `LocalVoiceCallService` emits these from its on-device speech
/// pipeline; in demo mode `MockVoiceCallService` emits a scripted sequence.
enum VoiceCallEvent: Equatable, Sendable {
    /// Transport/session setup has begun.
    case connecting
    /// Still setting up, with a short user-facing status line (for example the
    /// first-call download of the on-device speech models).
    case preparing(String)
    /// The call is live; the duration timer should start.
    case connected
    /// The assistant is idle and waiting for the user.
    case listening
    /// The assistant is thinking (`partial == nil`) or speaking
    /// (`partial` carries the in-progress spoken text for live captions).
    case assistantSpeaking(partial: String?)
    /// The user's microphone is picking up speech.
    case userSpeaking
    /// A finalized transcript message (user or assistant) was produced.
    case transcriptUpdated(ChatMessage)
    /// The call finished normally.
    case ended(reason: String?)
    /// The call failed to connect or dropped with an error.
    case failed(message: String)
    /// Life Story Interview only: the interviewer moved to question `item`, or
    /// closed the section (`sectionComplete`).
    case interviewProgress(item: String?, sectionComplete: Bool)
}

/// Real-time voice conversation with the AI companion (design §8,
/// architecture §5.5). Speech runs on the device; our proxy is the brain.
@MainActor
protocol VoiceCallService: AnyObject {

    /// Multicast stream of call events. Each access returns a fresh stream;
    /// subscribe *before* calling `startCall` so the `connecting` transition
    /// is observed (events are buffered per-stream once subscribed).
    var events: AsyncStream<VoiceCallEvent> { get }

    /// High-frequency (~30 Hz) stream of real-time normalized microphone and
    /// assistant playback audio levels for driving the live wavelength view.
    var audioLevels: AsyncStream<VoiceAudioLevels> { get }

    /// Begin a call whose transcript persists into `chats/{chatId}`.
    /// Pass `journalId`/`journalTitle` to anchor the AI on a specific entry.
    /// Throws when the call cannot be set up at all; failures after setup
    /// are reported via `events` (`.failed`).
    /// Pass `interview` to run the call as one sitting of the Life Story
    /// Interview instead of an open conversation.
    func startCall(chatId: String, journalId: String?, journalTitle: String?, interview: LifeInterviewSitting?) async throws

    /// Hang up. Emits `.ended` on the event stream.
    func endCall() async

    /// Mute or unmute the user's microphone.
    func setMuted(_ muted: Bool)
}

extension VoiceCallService {
    /// Default empty audio-level stream for mocks/test doubles that do not produce PCM audio.
    var audioLevels: AsyncStream<VoiceAudioLevels> {
        AsyncStream { $0.finish() }
    }

    /// An ordinary call with the companion.
    func startCall(chatId: String, journalId: String?, journalTitle: String?) async throws {
        try await startCall(chatId: chatId, journalId: journalId, journalTitle: journalTitle, interview: nil)
    }
}

/// Shared multicast helper for `VoiceCallService` implementations — same
/// continuation-registry pattern as `MockChatRepository`'s streams.
@MainActor
final class VoiceCallEventBroadcaster {

    private var continuations: [UUID: AsyncStream<VoiceCallEvent>.Continuation] = [:]

    /// Registers a new subscriber stream. The continuation is captured
    /// synchronously, so events sent after this call are buffered for the
    /// subscriber even before iteration begins.
    func makeStream() -> AsyncStream<VoiceCallEvent> {
        AsyncStream { continuation in
            let key = UUID()
            continuations[key] = continuation
            continuation.onTermination = { [weak self] _ in
                // onTermination runs off the main actor; hop back before
                // touching main-actor state.
                Task { @MainActor in
                    self?.continuations[key] = nil
                }
            }
        }
    }

    func send(_ event: VoiceCallEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }
}

/// Thread-safe, backpressure-bounded multicast broadcaster for real-time audio
/// level metering (~30 Hz). Can be called directly from audio tap threads.
final class VoiceAudioLevelBroadcaster: @unchecked Sendable {

    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<VoiceAudioLevels>.Continuation] = [:]

    func makeStream() -> AsyncStream<VoiceAudioLevels> {
        AsyncStream(bufferingPolicy: .bufferingNewest(4)) { continuation in
            let key = UUID()
            lock.lock()
            continuations[key] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.continuations[key] = nil
                self.lock.unlock()
            }
        }
    }

    func send(_ levels: VoiceAudioLevels) {
        lock.lock()
        let targets = Array(continuations.values)
        lock.unlock()
        for continuation in targets {
            continuation.yield(levels)
        }
    }
}
