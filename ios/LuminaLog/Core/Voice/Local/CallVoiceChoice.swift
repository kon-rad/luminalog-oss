import SwiftUI

/// Only these local voices are exposed to the user. The ID is stored on this device.
enum CallVoiceChoice: String, CaseIterable, Identifiable, Sendable {
    case heart = "af_heart"
    case bella = "af_bella"
    case adam = "am_adam"
    case emma = "bf_emma"
    case device = "device"

    static let storageKey = "callVoiceChoice.v1"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .heart: return "Heart"
        case .bella: return "Bella"
        case .adam: return "Adam"
        case .emma: return "Emma"
        case .device: return "Device voice"
        }
    }

    var isNeural: Bool { self != .device }

    static func saved(in defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: storageKey) ?? "") ?? .heart
    }
}

enum CallVoicePreparationError: LocalizedError {
    case unsupportedDevice

    var errorDescription: String? {
        switch self {
        case .unsupportedDevice:
            return "This iPhone uses the device voice because it has limited memory."
        }
    }
}

/// One shared preference for Settings, the call sheet and the live call.
@MainActor
final class CallVoicePreference: ObservableObject {
    static let shared = CallVoicePreference()

    @Published private(set) var selected: CallVoiceChoice
    @Published private(set) var effective: CallVoiceChoice?
    @Published private(set) var preparing: CallVoiceChoice?
    @Published private(set) var errorMessage: String?
    @Published private(set) var failedChoice: CallVoiceChoice?
    @Published private(set) var fallbackReason: String?

    @Published private(set) var warming: CallVoiceChoice?
    @Published private(set) var deviceForCall = false
    private var waitingReply: AsyncStream<Void>.Continuation?

    func beginWarmup(_ choice: CallVoiceChoice) {
        warming = choice
    }

    func finishWarmup() {
        warming = nil
        waitingReply?.finish()
        waitingReply = nil
    }

    func useDeviceForCall() {
        guard warming != nil else { return }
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
        return deviceForCall ? .device : choice
    }

    private let defaults: UserDefaults
    private let engines: LocalVoiceEngineProviding

    init(defaults: UserDefaults = .standard, engines: LocalVoiceEngineProviding = LocalVoiceEngines.shared) {
        self.defaults = defaults
        self.engines = engines
        self.selected = CallVoiceChoice.saved(in: defaults)
    }

    func select(_ choice: CallVoiceChoice) async {
        guard preparing == nil else { return }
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
        deviceForCall = false
        if choice != warming { finishWarmup() }
        defaults.set(choice.rawValue, forKey: CallVoiceChoice.storageKey)
        selected = choice
    }

    func reportEffective(_ choice: CallVoiceChoice, reason: String? = nil) {
        effective = choice
        fallbackReason = reason
    }

    func clearCall() {
        finishWarmup()
        deviceForCall = false
        effective = nil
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
            let capture = try await engines.prepare { [weak self] line in
                Task { @MainActor in
                    guard let self, self.run == id, !self.preparingPlayback else { return }
                    self.state = .loading(line)
                }
            }
            guard run == id else { return }
            let playback: CallVoiceChoice = capture.neuralVoice == nil ? .device : choice
            if playback.isNeural {
                preparingPlayback = true
                state = .loading("Preparing \(playback.title)…")
                try await engines.prepareVoice(playback)
            }
            guard run == id else { return }
            state = .ready(playback)
        } catch {
            guard run == id else { return }
            state = .failed
        }
    }
    private var preparingPlayback = false
}
