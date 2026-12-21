import AVFoundation
import SwiftUI

/// Shared voice picker for a live call and Settings. The sample is available
/// only outside a call so it cannot play over someone's conversation.
struct CallVoiceSelectionView: View {
    let inCall: Bool

    @ObservedObject private var preference = CallVoicePreference.shared
    @Environment(\.dismiss) private var dismiss
    @State private var previewing: CallVoiceChoice?
    @State private var previewError: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var player = CallVoicePreviewPlayer()

    private var neuralAvailable: Bool {
        ProcessInfo.processInfo.physicalMemory >= LocalVoiceEngines.neuralVoiceMinimumMemory
    }

    var body: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection(footer: neuralAvailable
                              ? "Voices speak on this iPhone. Another voice may need a one-time download."
                              : "This iPhone uses its device voice because it has limited memory.") {
                    ForEach(Array(CallVoiceChoice.allCases.enumerated()), id: \.element.id) { index, choice in
                        if index > 0 { ThemedDivider() }
                        ThemedRow { row(choice) }
                    }
                }

                if inCall {
                    ThemedSection {
                        ThemedRow {
                            Text("A change starts with the next reply. The current reply finishes in its original voice.")
                                .font(.uiBody)
                                .foregroundStyle(Color.textSecondary)
                        }
                    }
                    if let effective = preference.effective {
                        ThemedSection(header: "Now speaking") {
                            ThemedRow {
                                VStack(alignment: .leading, spacing: Spacing.xs) {
                                    Text(effective.title)
                                        .font(.uiBody)
                                        .foregroundStyle(Color.textPrimary)
                                    if let reason = preference.fallbackReason {
                                        Text(reason)
                                            .font(.captionText)
                                            .foregroundStyle(Color.textSecondary)
                                    }
                                }
                            }
                        }
                    }
                }

                if let error = preference.errorMessage ?? previewError {
                    ThemedSection {
                        ThemedRow {
                            VStack(alignment: .leading, spacing: Spacing.s) {
                                Text(error)
                                    .font(.uiBody)
                                    .foregroundStyle(Color.callErrorText)
                                    .accessibilityAddTraits(.updatesFrequently)
                                if let failed = preference.failedChoice {
                                    Button("Retry \(failed.title)") {
                                        Task { await preference.select(failed) }
                                    }
                                    .font(.uiBody.weight(.semibold))
                                    .foregroundStyle(Color.callActionText)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Call voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(Color.callActionText)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(CornerRadius.xLarge)
        .presentationBackground(Color.appBackground)
        .onDisappear {
            previewTask?.cancel()
            player.stop()
        }
    }

    private func row(_ choice: CallVoiceChoice) -> some View {
        HStack(spacing: Spacing.m) {
            Button {
                Task { await preference.select(choice) }
            } label: {
                HStack {
                    Text(choice.title)
                        .font(.uiBody)
                        .foregroundStyle(Color.textPrimary)
                    Spacer()
                    if preference.preparing == choice {
                        ProgressView().accessibilityLabel("Preparing \(choice.title)")
                    } else if preference.selected == choice {
                        Image(systemName: "checkmark")
                            .foregroundStyle(Color.callActionText)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(preference.preparing != nil || (choice.isNeural && !neuralAvailable))
            .accessibilityLabel("\(choice.title), \(preference.selected == choice ? "selected" : "select voice")")

            if !inCall && (choice == .device || neuralAvailable) {
                Button {
                    previewTask?.cancel()
                    player.stop()
                    previewError = nil
                    previewing = choice
                    previewTask = Task {
                        do {
                            let samples = try await LocalVoiceEngines.shared.sample(choice)
                            try Task.checkCancellation()
                            try await player.play(samples)
                        } catch is CancellationError {
                            // A new preview or dismissal stopped this sample.
                        } catch {
                            previewError = error.localizedDescription
                        }
                        previewing = nil
                    }
                } label: {
                    if previewing == choice { ProgressView() }
                    else { Image(systemName: "play.circle").foregroundStyle(Color.callActionText) }
                }
                .disabled(previewing != nil)
                .accessibilityLabel("Play \(choice.title) sample")
            }
        }
        .frame(minHeight: 44)
    }
}

/// Output-only preview player. It never starts the microphone or stores audio.
@MainActor
private final class CallVoicePreviewPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: VoiceAudioIO.playbackSampleRate,
        channels: 1,
        interleaved: false
    )!

    init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    func play(_ samples: [Float]) async throws {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: samples.count)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        #endif
        try engine.start()
        node.play()
        await node.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack)
        stop()
    }

    func stop() {
        node.stop()
        engine.stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
