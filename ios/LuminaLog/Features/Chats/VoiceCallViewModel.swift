import AVFoundation
import Foundation
import OSLog
import UIKit

/// Drives the voice call screen (design §8): creates the `.voice` chat,
/// starts the call, mirrors `VoiceCallEvent`s into UI state, and runs the
/// duration timer.
@MainActor
final class VoiceCallViewModel: ObservableObject {

    private static let logger = Logger(subsystem: "com.konradgnat.luminalog", category: "voice-call")

    /// Screen-level lifecycle.
    enum Phase: Equatable {
        case connecting
        case active
        case ended(reason: String?)
        case failed(message: String)
        /// User has no credits; the view should dismiss and show the credit store.
        case insufficientCredits
    }

    /// Who is "holding the floor" while the call is active — drives the orb.
    enum SpeakingState: Equatable {
        case listening
        case thinking
        case searchingWeb
        case assistantSpeaking
        case userSpeaking

        var caption: String {
            switch self {
            case .listening: return "Listening…"
            case .searchingWeb: return "Searching the web…"
            case .thinking: return "Thinking…"
            case .assistantSpeaking: return "Speaking…"
            case .userSpeaking: return "I hear you…"
            }
        }
    }

    enum DisplayMode: Equatable {
        case animation
        case transcript
    }

    enum WaveformSource: Equatable {
        case none
        case user
        case assistant
    }

    // MARK: - Published state

    @Published private(set) var phase: Phase = .connecting
    /// Status line under the connecting spinner (model download progress on the
    /// first call). Nil shows the default "Connecting…".
    @Published private(set) var connectingDetail: String?
    @Published private(set) var speakingState: SpeakingState = .listening
    /// Instantaneous smoothed audio level (0...1) for the active speaker.
    @Published private(set) var audioLevel: CGFloat = 0
    /// Rolling buffer of recent normalized audio levels (0...1), oldest first, newest last.
    @Published private(set) var audioLevels: [CGFloat] = Array(repeating: 0, count: VoiceCallViewModel.audioLevelSampleCount)
    static let audioLevelSampleCount = 48
    /// Live downsampled signed PCM waveform (-1...1) of whichever audio stream
    /// (microphone or assistant playback) is currently active.
    @Published private(set) var waveformSamples: [CGFloat] = Array(repeating: 0, count: VoiceAudioMeter.defaultWaveformPoints)
    /// Which audio stream is currently driving `waveformSamples`.
    @Published private(set) var activeWaveformSource: WaveformSource = .none
    @Published private(set) var transcript: [ChatMessage] = []
    /// In-progress assistant caption while it speaks.
    @Published private(set) var assistantPartial: String?
    #if os(visionOS)
    struct SpokenCaption: Hashable {
        let role: MessageRole
        let text: String
    }
    @Published private(set) var spokenCaption: SpokenCaption?
    #endif
    @Published private(set) var elapsedSeconds = 0
    @Published var displayMode: DisplayMode = .animation
    @Published private(set) var isMuted = false
    /// True when audio is routed to the loudspeaker; false when routed to the earpiece.
    @Published private(set) var isSpeakerOn = true
    /// True when the proximity sensor detects the phone is held to the user's ear.
    @Published private(set) var isNearEar = false
    /// The `.voice` chat backing this call (created on start).
    @Published private(set) var chat: Chat?
    /// True when fewer than ~1 minute of credit remains — drives the warning pill.
    @Published private(set) var lowCreditWarning = false
    /// True once the call was auto-ended because the credit budget ran out.
    @Published private(set) var outOfCredits = false
    /// Life Story Interview: the question the interviewer is on.
    @Published private(set) var interviewItemKey: String?
    /// Life Story Interview: true once the interviewer has closed the section.
    @Published private(set) var interviewSectionComplete = false

    private var conversation: VoiceCallConversation?
    var videoService: LocalVoiceCallService? { voice as? LocalVoiceCallService }
    var usesOnDeviceSpeech: Bool { voice is LocalVoiceCallService }
    /// Only Argo (your journaling companion) supports changing the call voice.
    /// All other personas use their predefined voice (or your cloned voice for your AI clone).
    var canChangeVoice: Bool { companion == nil }

    private let voice: VoiceCallService
    private let chats: ChatRepository
    private let credits: CreditService
    /// Optional callback fired once a voice call or Life Story sitting ends with transcript messages.
    var onCallEnded: ((Chat, [ChatMessage]) -> Void)?
    let companion: JournalCompanion?
    #if os(visionOS)
    var supportsStandingArgo: Bool {
        mirrorId == nil && interview == nil && (companion?.isArgo ?? true)
    }
    #endif
    let journalTitle: String?
    private let journalId: String?
    private let mirrorId: String?
    /// Set when this call is one sitting of the Life Story Interview.
    let interview: LifeInterviewSitting?
    private var eventsTask: Task<Void, Never>?
    private var levelsTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var balanceTask: Task<Void, Never>?
    private var proximityObserver: NSObjectProtocol?
    private var hasStarted = false
    private var hangUpRequested = false
    /// Set to true when `.connected` fires; prevents charging for failed connection attempts.
    private var callWasConnected = false
    /// Seconds of call time the current balance buys (credits × 6 min). Snapshotted
    /// at `.connected` and raised live if the user tops up mid-call.
    private var budgetSeconds = 0

    init(voice: VoiceCallService, chats: ChatRepository, credits: CreditService, journalId: String? = nil, journalTitle: String? = nil, mirrorId: String? = nil, interview: LifeInterviewSitting? = nil, companion: JournalCompanion? = nil) {
        self.companion = companion
        self.voice = voice
        self.chats = chats
        self.credits = credits
        self.journalId = journalId
        self.mirrorId = mirrorId
        self.journalTitle = journalTitle
        self.interview = interview
        self.interviewItemKey = interview?.startItem
    }

    deinit {
        eventsTask?.cancel()
        levelsTask?.cancel()
        timerTask?.cancel()
        balanceTask?.cancel()
    }

    // MARK: - Derived state

    var durationText: String {
        String(format: "%d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
    }

    /// The question to show on screen during an interview sitting.
    var interviewItem: LifeInterviewItem? {
        interview?.section.item(interviewItemKey)
    }

    /// "2 of 4" for the current question, nil outside an interview.
    var interviewPositionText: String? {
        guard let section = interview?.section,
              let index = section.items.firstIndex(where: { $0.key == interviewItemKey }) else { return nil }
        return "\(index + 1) of \(section.items.count)"
    }

    // MARK: - Lifecycle

    /// Creates the voice chat, subscribes to call events (before starting,
    /// so `connecting` is observed), then starts the call. Idempotent.
    /// The retained credit gate is dormant while VoiceCreditPolicy is off.
    func start() async {
        guard !hasStarted else { return }
        hasStarted = true

        if VoiceCreditPolicy.isEnabled && !DevFlags.devMode {
            let balance = await credits.currentBalance()
            guard balance >= 1 else {
                phase = .insufficientCredits
                return
            }
        }

        do {
            connectingDetail = "Setting up conversation…"
            if usesOnDeviceSpeech, AVAudioApplication.shared.recordPermission == .granted {
                Task { await LocalVoiceEngines.shared.startCachedRecognition() }
                // A downloaded voice needs no chat, journal or mic samples. The
                // service joins this same cached load once the chat is authorized.
                let choice = companion?.resolvedCallVoice ?? CallVoicePreference.shared.selected
                let thermal = ProcessInfo.processInfo.thermalState
                if interview == nil, choice.isNeural, choice != .personal,
                   thermal != .serious, thermal != .critical {
                    Task { try? await LocalVoiceEngines.shared.prepareVoice(choice) }
                }
            }
            let chat: Chat
            if let interview {
                chat = try await chats.createInterviewChat(
                    title: interview.chatTitle,
                    interviewId: interview.interviewId,
                    section: interview.section.key,
                    item: interview.startItem
                )
            } else {
                chat = try await chats.startConversation(
                    kind: .voice, companion: companion, journalId: journalId,
                    journalTitle: journalTitle, mirrorId: mirrorId
                )
            }
            self.chat = chat
            let conversation = VoiceCallConversation(chat: chat, lockedVoice: companion?.resolvedCallVoice,
                                                     isPersonalClone: companion?.isUserClone == true)
            try Task.checkCancellation()
            guard !hangUpRequested else { return }
            self.conversation = conversation
            observeCall()
            try await voice.startCall(conversation: conversation, interview: interview)
        } catch {
            conversation = nil
            Self.logger.error("start call failed: \(error.localizedDescription, privacy: .public)")
            eventsTask?.cancel()
            stopAudioLevels()
            stopTimer()
            phase = .failed(message: error.localizedDescription)
        }
    }

    private func observeCall() {
        let stream = voice.events
        eventsTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                self.handle(event)
            }
        }

        let levelStream = voice.audioLevels
        levelsTask = Task { [weak self] in
            for await levels in levelStream {
                guard let self, !Task.isCancelled else { return }
                self.ingestAudioLevels(levels)
            }
        }
    }

    func endCall() async {
        hangUpRequested = true
        guard let conversation, (try? conversation.checkAccount()) != nil else { return }
        await voice.endCall()
    }

    func toggleMute() {
        isMuted.toggle()
        guard let conversation, (try? conversation.checkAccount()) != nil else { return }
        voice.setMuted(isMuted)
    }

    func toggleSpeaker() {
        isSpeakerOn.toggle()
        applyAudioRoute(speaker: isSpeakerOn)
    }

    func toggleDisplayMode() {
        displayMode = displayMode == .animation ? .transcript : .animation
    }

    // MARK: - Event handling

    private func handle(_ event: VoiceCallEvent) {
        guard let conversation, (try? conversation.checkAccount()) != nil else { return }
        switch event {
        case .connecting:
            phase = .connecting

        case .preparing(let detail):
            connectingDetail = detail

        case .connected:
            phase = .active
            speakingState = .listening
            callWasConnected = true
            setScreenAwake(true)
            setProximityMonitoring(true)
            if VoiceCreditPolicy.isEnabled && !DevFlags.devMode { startBudgetTracking() }
            startTimer()

        case .listening:
            speakingState = .listening
            assistantPartial = nil

        case .userSpeaking:
            speakingState = .userSpeaking

        case .webSearch(let active):
            speakingState = active ? .searchingWeb : .thinking

        case .assistantSpeaking(let partial):
            speakingState = partial == nil ? .thinking : .assistantSpeaking
            #if os(visionOS)
            // The service emits cumulative text at each clip's first mixer output.
            // Display the current clip, never the unplayed remainder of a reply.
            if let partial {
                let previous = assistantPartial ?? ""
                let phrase = partial.hasPrefix(previous) ? String(partial.dropFirst(previous.count)) : partial
                let text = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { spokenCaption = SpokenCaption(role: .assistant, text: text) }
            }
            #endif
            assistantPartial = partial

        case .transcriptUpdated(let message):
            transcript.append(message)
            #if os(visionOS)
            if message.role == .user || spokenCaption?.role != .assistant {
                spokenCaption = SpokenCaption(role: message.role, text: message.text)
            }
            #endif
            if message.role == .assistant {
                assistantPartial = nil
            }
            // A live vault call already stages each turn locally and publishes the
            // combined call at hang-up. Legacy chats still need their individual
            // encrypted message writes, including Firestore accounts.
            if !conversation.chat.isTemporary && !conversation.chat.id.hasPrefix("live-") {
                Task { [chats] in
                    do {
                        try conversation.checkAccount()
                        try await chats.appendMessage(message, to: conversation.chat.id)
                        try conversation.checkAccount()
                    } catch {
                        guard (try? conversation.checkAccount()) != nil else { return }
                        Self.logger.error("voice transcript persistence failed: \(error.localizedDescription, privacy: .private)")
                    }
                }
            }

        case .interviewProgress(let item, let sectionComplete):
            if let item { interviewItemKey = item }
            if sectionComplete { interviewSectionComplete = true }
            Task { [chats] in
                do {
                    try conversation.checkAccount()
                    try await chats.updateInterviewProgress(chatId: conversation.chat.id, item: item, sectionDone: sectionComplete)
                } catch {
                    guard (try? conversation.checkAccount()) != nil else { return }
                    Self.logger.error("voice interview progress persistence failed: \(error.localizedDescription, privacy: .private)")
                }
            }

        case .ended(let reason):
            self.conversation = nil
            eventsTask?.cancel()
            stopTimer()
            stopAudioLevels()
            setScreenAwake(false)
            setProximityMonitoring(false)
            deductCreditsForCall()
            if var endedChat = chat, !endedChat.isTemporary, !transcript.isEmpty {
                endedChat.endedReason = reason
                endedChat.lastMessageAt = transcript.last?.createdAt ?? Date()
                onCallEnded?(endedChat, transcript)
            }
            phase = .ended(reason: outOfCredits ? "You're out of credits." : reason)

        case .failed(let message):
            self.conversation = nil
            eventsTask?.cancel()
            stopTimer()
            stopAudioLevels()
            setScreenAwake(false)
            setProximityMonitoring(false)
            deductCreditsForCall()
            phase = .failed(message: message)
        }
    }

    // MARK: - Live audio metering

    /// Updates `audioLevel`, `audioLevels`, and `waveformSamples` from real-time
    /// microphone and assistant playback audio buffers.
    func ingestAudioLevels(_ levels: VoiceAudioLevels) {
        let mic = isMuted ? 0 : levels.mic
        let playback = levels.playback
        let noiseFloor: Float = 0.015

        let raw: Float
        let targetWave: [Float]
        let source: WaveformSource

        if playback > noiseFloor && (speakingState == .assistantSpeaking || playback >= mic) {
            raw = playback
            targetWave = levels.playbackWaveform
            source = .assistant
        } else if mic > noiseFloor {
            raw = mic
            targetWave = levels.micWaveform
            source = .user
        } else {
            raw = 0
            targetWave = []
            source = .none
        }

        let clamped = CGFloat(max(0, min(1, raw)))
        // Fast attack so syllables snap up immediately; smooth decay on pauses.
        let alpha: CGFloat = clamped >= audioLevel ? 0.65 : 0.28
        let smoothed = audioLevel + (clamped - audioLevel) * alpha
        let settled = smoothed < 0.004 ? 0 : smoothed

        audioLevel = settled
        activeWaveformSource = settled > 0 ? source : .none
        audioLevels.append(settled)
        if audioLevels.count > Self.audioLevelSampleCount {
            audioLevels.removeFirst(audioLevels.count - Self.audioLevelSampleCount)
        }

        let pointCount = VoiceAudioMeter.defaultWaveformPoints
        var nextWave = waveformSamples.count == pointCount
            ? waveformSamples
            : Array(repeating: CGFloat(0), count: pointCount)
        if targetWave.count == pointCount {
            for idx in 0..<pointCount {
                let target = CGFloat(max(-1, min(1, targetWave[idx])))
                let current = nextWave[idx]
                let step: CGFloat = abs(target) >= abs(current) ? 0.72 : 0.35
                let updated = current + (target - current) * step
                nextWave[idx] = abs(updated) < 0.004 ? 0 : updated
            }
        } else {
            for idx in 0..<pointCount {
                let decayed = nextWave[idx] * 0.62
                nextWave[idx] = abs(decayed) < 0.004 ? 0 : decayed
            }
        }
        waveformSamples = nextWave
    }

    private func stopAudioLevels() {
        levelsTask?.cancel()
        levelsTask = nil
        audioLevel = 0
        activeWaveformSource = .none
        audioLevels = Array(repeating: 0, count: Self.audioLevelSampleCount)
        waveformSamples = Array(repeating: 0, count: VoiceAudioMeter.defaultWaveformPoints)
    }

    // MARK: - Credit budget (live metering)

    /// Snapshots the call-time budget from the current balance and keeps it in
    /// sync with the live balance stream so a mid-call top-up extends the call.
    private func startBudgetTracking() {
        Task { [weak self] in
            guard let self else { return }
            let balance = await self.credits.currentBalance()
            self.budgetSeconds = max(self.budgetSeconds, balance * CreditPack.minutesPerCredit * 60)
        }
        guard balanceTask == nil else { return }
        balanceTask = Task { [weak self] in
            guard let stream = self?.credits.balanceStream() else { return }
            for await balance in stream {
                guard let self, !Task.isCancelled else { return }
                self.budgetSeconds = max(self.budgetSeconds, balance * CreditPack.minutesPerCredit * 60)
            }
        }
    }

    /// Called each timer tick: raises the low-credit warning near the end and
    /// auto-ends the call once the budget is exhausted.
    private func checkBudget() {
        guard VoiceCreditPolicy.isEnabled else { return }
        guard budgetSeconds > 0 else { return }
        let remaining = budgetSeconds - elapsedSeconds
        lowCreditWarning = remaining > 0 && remaining <= 60
        if remaining <= 0 && !outOfCredits {
            outOfCredits = true
            lowCreditWarning = false
            Task { [weak self] in await self?.endCall() }
        }
    }

    // MARK: - Screen wake

    /// Keeps the screen awake while the call is live (idle-timer auto-lock off).
    private func setScreenAwake(_ on: Bool) {
        UIApplication.shared.isIdleTimerDisabled = on
    }

    /// Safety net for the view's `onDisappear` — always re-enable auto-lock and
    /// disable proximity monitoring.
    func releaseScreenWake() {
        setScreenAwake(false)
        setProximityMonitoring(false)
    }

    // MARK: - Proximity & audio route

    #if os(visionOS)
    // visionOS owns the route. There is no earpiece or proximity sensor.
    private func setProximityMonitoring(_ on: Bool) {}
    private func applyAudioRoute(speaker: Bool) {}
    #else
    private func setProximityMonitoring(_ on: Bool) {
        UIDevice.current.isProximityMonitoringEnabled = on
        if on {
            guard proximityObserver == nil else { return }
            proximityObserver = NotificationCenter.default.addObserver(
                forName: UIDevice.proximityStateDidChangeNotification,
                object: UIDevice.current,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleProximityChange()
                }
            }
        } else {
            if let observer = proximityObserver {
                NotificationCenter.default.removeObserver(observer)
                proximityObserver = nil
            }
            isNearEar = false
        }
    }

    private func handleProximityChange() {
        let near = UIDevice.current.proximityState
        isNearEar = near
        if near && isSpeakerOn {
            // Bringing the phone to the ear switches from speakerphone to earpiece.
            isSpeakerOn = false
            applyAudioRoute(speaker: false)
        }
    }

    private func applyAudioRoute(speaker: Bool) {
        do {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(speaker ? .speaker : .none)
        } catch {
            Self.logger.error("audio route override failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    #endif

    // MARK: - Credit deduction

    private func deductCreditsForCall() {
        guard VoiceCreditPolicy.isEnabled, !DevFlags.devMode, callWasConnected, elapsedSeconds > 0 else { return }
        callWasConnected = false
        // 1 credit = 6 minutes (docs/PRICING.md); round partial blocks up, min 1.
        let secondsPerCredit = Double(CreditPack.minutesPerCredit * 60)
        let creditsUsed = max(1, Int(ceil(Double(elapsedSeconds) / secondsPerCredit)))
        Task { [weak self] in
            guard let self else { return }
            try? await credits.deductCredits(creditsUsed)
            Self.logger.info("deducted \(creditsUsed) credit(s) for \(self.elapsedSeconds)s call")
        }
    }

    // MARK: - Duration timer

    private func startTimer() {
        guard timerTask == nil else { return }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.elapsedSeconds += 1
                self.checkBudget()
            }
        }
    }

    private func stopTimer() {
        timerTask?.cancel()
        timerTask = nil
    }
}

// MARK: - Preview hooks

#if DEBUG
extension VoiceCallViewModel {
    static func preview(balance: Int = 5) -> VoiceCallViewModel {
        let chats = MockChatRepository()
        return VoiceCallViewModel(
            voice: MockVoiceCallService(chats: chats),
            chats: chats,
            credits: MockCreditService(balance: balance)
        )
    }

    /// Seeds state so previews can render each phase without a live call.
    func setPreviewState(
        phase: Phase,
        speakingState: SpeakingState = .listening,
        transcript: [ChatMessage] = [],
        assistantPartial: String? = nil,
        elapsedSeconds: Int = 0,
        displayMode: DisplayMode = .animation,
        chat: Chat? = nil
    ) {
        self.chat = chat
        self.phase = phase
        self.speakingState = speakingState
        self.transcript = transcript
        self.assistantPartial = assistantPartial
        self.elapsedSeconds = elapsedSeconds
        self.displayMode = displayMode
    }

    /// Prevents `start()` from kicking off a real (mock) call in previews.
    func disableStartForPreviews() {
        hasStarted = true
    }

    /// Seed the elapsed clock without the real timer (metering tests).
    func setElapsedForTesting(_ seconds: Int) { elapsedSeconds = seconds }

    /// Seed the call-time budget directly (metering tests).
    func primeBudgetForTesting(_ seconds: Int) { budgetSeconds = seconds }

    /// Mark the call as connected so deduction tests exercise the charge path.
    func markConnectedForTesting() { callWasConnected = true }

    /// Drive a single budget check (metering tests).
    func checkBudgetForTesting() { checkBudget() }
}
#endif
