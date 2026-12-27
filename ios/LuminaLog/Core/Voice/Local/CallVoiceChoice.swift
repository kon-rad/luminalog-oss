import SwiftUI

/// Only these local voices are exposed to the user. The ID is stored on this device.
enum CallVoiceChoice: String, CaseIterable, Identifiable, Sendable {
    case heart = "af_heart"
    case bella = "af_bella"
    case adam = "am_adam"
    case emma = "bf_emma"
    case nicole = "af_nicole"
    case sarah = "af_sarah"
    case michael = "am_michael"
    case puck = "am_puck"
    case isabella = "bf_isabella"
    case george = "bm_george"
    case fable = "bm_fable"
    case personal = "pocket-personal"
    case device = "device"

    static let storageKey = "callVoiceChoice.v1"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .heart: return "Heart"
        case .bella: return "Bella"
        case .adam: return "Adam"
        case .emma: return "Emma"
        case .nicole: return "Nicole"
        case .sarah: return "Sarah"
        case .michael: return "Michael"
        case .puck: return "Puck"
        case .isabella: return "Isabella"
        case .george: return "George"
        case .fable: return "Fable"
        case .personal: return "My Voice"
        case .device: return "Device voice"
        }
    }

    var isMaleKokoro: Bool {
        switch self {
        case .adam, .michael, .puck, .george, .fable: return true
        case .heart, .bella, .emma, .nicole, .sarah, .isabella, .personal, .device: return false
        }
    }

    var isNeural: Bool { self != .device }

    // Only the four voices supported by the speech API have a hosted copy.
    var hasHostedCopy: Bool { [.heart, .bella, .adam, .emma].contains(self) }

    var startupVoice: Self? {
        switch self {
        case .personal, .device: return nil
        case .heart, .bella, .adam, .emma: return self
        default: return isMaleKokoro ? .adam : .heart
        }
    }

    static func saved(in defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: storageKey) ?? "") ?? .heart
    }
}

enum CallVoicePreparationError: LocalizedError {
    case unsupportedDevice

    var errorDescription: String? {
        switch self {
        case .unsupportedDevice:
            return "This iPhone has limited memory. Choose Device voice to use calls."
        }
    }
}

/// One shared preference for Settings, the call sheet and the live call.
@MainActor
final class CallVoicePreference: ObservableObject {
    static let shared = CallVoicePreference()

    private static let allowDeviceKey = "callVoice.allowDevice.v1"
    private static let previousVoiceKey = "callVoice.previousNeural.v1"
    @Published private(set) var allowsDeviceVoice: Bool
    @Published private var stockChoice: CallVoiceChoice

    private static func previousVoice(in defaults: UserDefaults) -> CallVoiceChoice {
        guard let id = defaults.string(forKey: previousVoiceKey),
              let choice = CallVoiceChoice(rawValue: id), choice != .device, choice != .personal else { return .heart }
        return choice
    }

    func setAllowsDeviceVoice(_ allowed: Bool) {
        defaults.set(allowed, forKey: Self.allowDeviceKey)
        allowsDeviceVoice = allowed
        guard !allowed else { return }
        deviceForCall = false
        if stockChoice == .device {
            stockChoice = Self.previousVoice(in: defaults)
            defaults.set(stockChoice.rawValue, forKey: CallVoiceChoice.storageKey)
        }
        if effective == .device {
            effective = nil
            speechHosted = nil
            fallbackReason = nil
        }
        CallPreparation.shared.invalidate()
    }

    var selected: CallVoiceChoice {
        if let key = PersonalCallVoice.selectionKey, defaults.bool(forKey: key),
           PersonalCallVoice.exists { return .personal }
        return stockChoice
    }

    func personalVoiceDeleted() {
        if effective == .personal { effective = nil }
        CallPreparation.shared.invalidate()
        objectWillChange.send()
    }
    @Published private(set) var effective: CallVoiceChoice?
    @Published private(set) var preparing: CallVoiceChoice?
    @Published private(set) var errorMessage: String?
    @Published private(set) var failedChoice: CallVoiceChoice?
    @Published private(set) var fallbackReason: String?

    @Published private(set) var renderingPersonal = false
    private var renderID: UUID?

    func beginPersonalRender() -> UUID {
        let id = UUID()
        renderID = id
        renderingPersonal = true
        return id
    }

    func endPersonalRender(_ id: UUID) {
        guard renderID == id else { return }
        renderID = nil
        renderingPersonal = false
    }

    @Published private(set) var warming: CallVoiceChoice?
    @Published private(set) var deviceForCall = false
    /// Where the last reply was spoken and the last utterance transcribed; nil before the first.
    @Published private(set) var speechHosted: Bool?
    @Published private(set) var recognitionHosted: Bool?
    private var waitingReply: AsyncStream<Void>.Continuation?

    func beginWarmup(_ choice: CallVoiceChoice) {
        warming = choice
    }

    func finishWarmup() {
        warming = nil
        waitingReply?.finish()
        waitingReply = nil
    }

    @Published private(set) var unavailableVoice: CallVoiceChoice?
    @Published private(set) var recoveryMessage: String?
    private var recovery: AsyncStream<CallVoiceChoice>.Continuation?

    func waitForRecovery(of choice: CallVoiceChoice, message: String? = nil) async -> CallVoiceChoice? {
        let (stream, signal) = AsyncStream<CallVoiceChoice>.makeStream()
        cancelRecovery()
        recovery = signal
        recoveryMessage = message
        unavailableVoice = choice
        for await voice in stream { return voice }
        return nil
    }

    func cancelRecovery() {
        if let renderID { endPersonalRender(renderID) }
        recovery?.finish()
        recovery = nil
        unavailableVoice = nil
        recoveryMessage = nil
    }

    func retryVoice() {
        recovery?.yield(unavailableVoice ?? selected)
        cancelRecovery()
    }

    func useDeviceForCall() {
        guard allowsDeviceVoice, warming != nil || unavailableVoice != nil else { return }
        recovery?.yield(.device)
        cancelRecovery()
        deviceForCall = true
        finishWarmup()
    }

    /// Resolve once per reply. Finishing the stream lets a stalled first
    /// sentence proceed immediately even if Core ML is still initializing.
    func replyVoice(for choice: CallVoiceChoice) async -> CallVoiceChoice {
        if warming == choice {
            let (stream, signal) = AsyncStream<Void>.makeStream()
            waitingReply?.finish()
            waitingReply = signal
            for await _ in stream {}
        }
        if !allowsDeviceVoice && choice == .device { return selected }
        return deviceForCall && allowsDeviceVoice ? .device : choice
    }

    private let defaults: UserDefaults
    private let engines: LocalVoiceEngineProviding

    init(defaults: UserDefaults = .standard, engines: LocalVoiceEngineProviding = LocalVoiceEngines.shared) {
        self.defaults = defaults
        self.engines = engines
        let allowed = defaults.object(forKey: Self.allowDeviceKey) as? Bool ?? true
        self.allowsDeviceVoice = allowed
        let saved = CallVoiceChoice.saved(in: defaults)
        self.stockChoice = !allowed && saved == .device ? Self.previousVoice(in: defaults) : saved
    }

    func select(_ choice: CallVoiceChoice) async {
        guard preparing == nil, choice != .device || allowsDeviceVoice else { return }
        let ownerKey = PersonalCallVoice.selectionKey
        errorMessage = nil
        failedChoice = nil
        if choice.isNeural {
            preparing = choice
            defer { preparing = nil }
            do {
                try await engines.prepareVoice(choice)
            } catch {
                errorMessage = error.localizedDescription
                failedChoice = choice
                return
            }
        }
        guard ownerKey == PersonalCallVoice.selectionKey else { return }
        if choice == .personal && !PersonalCallVoice.exists { return }
        deviceForCall = false
        if choice != warming { finishWarmup() }
        if let ownerKey { defaults.set(choice == .personal, forKey: ownerKey) }
        if choice != .personal {
            if choice == .device && stockChoice != .device {
                defaults.set(stockChoice.rawValue, forKey: Self.previousVoiceKey)
            }
            defaults.set(choice.rawValue, forKey: CallVoiceChoice.storageKey)
            stockChoice = choice
        }
        objectWillChange.send()
        if unavailableVoice != nil { retryVoice() }
    }

    func reportEffective(_ choice: CallVoiceChoice, reason: String? = nil, hosted: Bool = false) {
        effective = choice
        fallbackReason = reason
        speechHosted = hosted
    }

    func reportRecognition(hosted: Bool) {
        recognitionHosted = hosted
    }

    /// One line for the call screen: where speaking and listening run right now.
    var sourceSummary: String? {
        guard speechHosted != nil || recognitionHosted != nil else { return nil }
        func place(_ hosted: Bool?) -> String? { hosted.map { $0 ? "Argo server" : "this iPhone" } }
        return [place(speechHosted).map { "Speaking: \($0)" }, place(recognitionHosted).map { "Listening: \($0)" }]
            .compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    func clearCall() {
        cancelRecovery()
        finishWarmup()
        deviceForCall = false
        effective = nil
        speechHosted = nil
        recognitionHosted = nil
        fallbackReason = nil
    }
}

/// Settings and the call join the same capture load. No audio session,
/// microphone, chat or journal data is needed here.
@MainActor
final class CallPreparation: ObservableObject {
    static let shared = CallPreparation()
    enum State: Equatable {
        case idle, loading(String), ready(CallVoiceChoice), failed
    }
    @Published private(set) var state: State = .idle
    private var run: UUID?
    private let engines: LocalVoiceEngineProviding

    init(engines: LocalVoiceEngineProviding = LocalVoiceEngines.shared) {
        self.engines = engines
    }

    func invalidate() {
        run = nil
        state = .idle
    }

    func prepare(_ choice: CallVoiceChoice) async {
        guard run == nil else { return }
        let id = UUID()
        run = id
        preparingPlayback = false
        defer { if run == id { run = nil } }
        state = .loading("Checking speech files…")
        do {
            Task { await SmartTurn.shared.prepare() }
            let capture = try await engines.prepare { [weak self] line in
                Task { @MainActor in
                    guard let self, self.run == id, !self.preparingPlayback else { return }
                    self.state = .loading(line)
                }
            }
            guard run == id else { return }
            if choice.isNeural {
                guard capture.neuralVoice != nil else { throw CallVoicePreparationError.unsupportedDevice }
                preparingPlayback = true
                state = .loading("Preparing \(choice.title)…")
                try await engines.prepareVoice(choice)
            }
            guard run == id else { return }
            state = .ready(choice)
        } catch {
            guard run == id else { return }
            state = .failed
        }
    }
    private var preparingPlayback = false
}
