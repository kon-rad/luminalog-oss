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

    @State private var enrolling = false
    @State private var removing = false
    @State private var hosting = PersonalCallVoice.hosted
    @State private var hasProfile = PersonalCallVoice.exists

    private var neuralAvailable: Bool {
        ProcessInfo.processInfo.physicalMemory >= LocalVoiceEngines.neuralVoiceMinimumMemory
    }

    private var choices: [CallVoiceChoice] {
        CallVoiceChoice.allCases.filter {
            ($0 != .personal || hasProfile) && ($0 != .device || preference.allowsDeviceVoice)
        }
    }

    var body: some View {
        NavigationStack {
            ThemedScroll {
                if !inCall {
                    ThemedSection(footer: "Turn off to hide Apple’s voice during calls. You can still use My Voice and downloaded voices on supported iPhones.") {
                        ThemedRow {
                            Toggle("Allow Device voice", isOn: Binding(
                                get: { preference.allowsDeviceVoice },
                                set: { allowed in
                                    if !allowed && previewing == .device {
                                        previewTask?.cancel()
                                        player.stop()
                                    }
                                    preference.setAllowsDeviceVoice(allowed)
                                }
                            ))
                        }
                    }
                }
                ThemedSection(footer: neuralAvailable
                              ? "Sets the voice for Argo, your journaling companion. Other personas use their predefined voice. Your iPhone recognizes speech. While voices load, Argo may send the greeting and first answer to Venice for speech. Some voices start as Heart or Adam. My Voice runs locally unless you enable server speech for AI Clone."
                              : "This iPhone needs Device voice for spoken replies. Enable it in Settings → Call voice.") {
                    ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                        if index > 0 { ThemedDivider() }
                        ThemedRow { row(choice) }
                    }
                }

                if !inCall && hasProfile {
                    ThemedSection(footer: "For AI Clone calls, send your encrypted voice profile and each reply to Argo. Argo decrypts them in memory to speak and does not retain them in the speech service. Your recording and vault keys stay here. If unavailable, retry the same voice locally.") {
                        ThemedRow {
                            Toggle("Use Argo server for AI Clone", isOn: Binding(
                                get: { hosting },
                                set: { value in
                                    PersonalCallVoice.setHosted(value)
                                    hosting = PersonalCallVoice.hosted
                                }
                            ))
                        }
                    }
                }
                if !inCall && (neuralAvailable || hasProfile) {
                    ThemedSection(footer: "My Voice previews use Pocket TTS on this iPhone. Additional voices may require a download.") {
                        if neuralAvailable {
                            ThemedRow {
                                Button(hasProfile ? "Record My Voice again" : "Create My Voice") {
                                    enrolling = true
                                }
                                .disabled(previewing != nil || preference.preparing != nil)
                            }
                        }
                        if hasProfile {
                            ThemedRow {
                                Button("Delete My Voice", role: .destructive) { removing = true }
                                    .disabled(previewing != nil || preference.preparing != nil)
                            }
                        }
                    }
                }

                if !inCall {
                    ThemedSection {
                        ThemedRow {
                            VStack(alignment: .leading, spacing: Spacing.s) {
                                Text("Speech models").font(.uiBody)
                                Link("Pocket TTS by Kyutai · CC BY 4.0", destination: URL(string: "https://huggingface.co/kyutai/pocket-tts")!)
                                Link("Kokoro by hexgrad · Apache 2.0", destination: URL(string: "https://huggingface.co/hexgrad/Kokoro-82M")!)
                                Link("Smart Turn by Daily · BSD 2-Clause", destination: URL(string: "https://huggingface.co/aufklarer/Smart-Turn-v3.2-CoreML/blob/main/LICENSE")!)
                            }.font(.captionText)
                        }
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
        .sheet(isPresented: $enrolling) {
            PersonalVoiceEnrollment {
                hosting = false
                hasProfile = true
                Task { await preference.select(.personal) }
            }
        }
        .confirmationDialog("Delete this voice profile from this iPhone?", isPresented: $removing) {
            Button("Delete My Voice", role: .destructive) {
                guard let owner = PersonalCallVoice.owner else { return }
                do {
                    try PersonalCallVoice.delete(for: owner)
                    hasProfile = false
                    preference.personalVoiceDeleted()
                    Task { await PocketCallSpeaker.shared.unload() }
                } catch { previewError = "Couldn’t delete My Voice. Try again." }
            }
        } message: { Text("Existing call recordings will remain in your journal.") }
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
            .argoPlainButton()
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
final class CallVoicePreviewPlayer {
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
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        try engine.start()
        node.play()
        await node.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack)
        stop()
    }

    func stop() {
        node.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
