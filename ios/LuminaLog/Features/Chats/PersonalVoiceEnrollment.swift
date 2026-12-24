import AVFoundation
import FluidAudio
import SwiftUI

@MainActor
struct PersonalVoiceEnrollment: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var consent = false
    @State private var busy = false
    @State private var seconds = 0
    @State private var status = ""
    @State private var candidate: PocketTtsVoiceData?
    @State private var recorder: AVAudioRecorder?
    @State private var player = CallVoicePreviewPlayer()
    @State private var work: Task<Void, Never>?
    @State private var owner = PersonalCallVoice.owner
    var saveButtonTitle = "Save and use My Voice"
    let onSave: () -> Void

    var body: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection {
                    ThemedRow {
                        VStack(spacing: Spacing.m) {
                            Text("Your voice on this device").font(.uiBody.bold())
                            Text("Read the line aloud in a quiet place. Pocket TTS downloads its English models and creates a synthetic voice here. The recording is discarded. Only an encrypted voice profile is saved if you accept the preview.")
                            Text("Calls may still use online transcription, chat and recording sync.")
                            Toggle("This is my own voice and I agree to create a synthetic copy.", isOn: $consent)
                                .disabled(busy || candidate != nil)
                        }
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                    }
                }
                ThemedSection {
                    ThemedRow {
                        VStack(spacing: Spacing.m) {
                            Text("Read at your normal pace").font(.uiBody.bold())
                            Text("This morning I walked down to the water. The air was cool, the streets were quiet, and I felt ready for the day.")
                                .font(.title3)
                            if busy {
                                VStack(spacing: Spacing.s) {
                                    ProgressView()
                                    Text(seconds > 0 ? "Recording · \(seconds) seconds left" : status)
                                }
                                .frame(maxWidth: .infinity)
                                .accessibilityElement(children: .combine)
                            } else {
                                if !status.isEmpty { Text(status).foregroundStyle(Color.textSecondary) }
                                Button(candidate == nil ? "Record for 10 seconds" : "Record again") {
                                    busy = true
                                    candidate = nil
                                    work = Task { await record() }
                                }.disabled(!consent)
                                if let candidate, let owner {
                                    Button(saveButtonTitle) {
                                        do {
                                            try PersonalCallVoice.save(candidate, for: owner)
                                            onSave()
                                            dismiss()
                                        } catch { status = "Couldn’t save. Check your journal is unlocked and try again." }
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                    }
                }
            }
            .font(.uiBody)
            .foregroundStyle(Color.textPrimary)
            .tint(Color.accentWarm)
            .buttonStyle(.bordered)
            .controlSize(.large)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("My Voice").font(.uiBody.bold()).foregroundStyle(Color.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.foregroundStyle(Color.accentText)
                }
            }
            .onDisappear { cancel() }
            .onChange(of: phase) { _, value in if value == .background { cancel(); dismiss() } }
        }
    }

    private func stopRecording() {
        guard let recorder else { return }
        recorder.stop()
        recorder.deleteRecording()
        self.recorder = nil
        seconds = 0
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func cancel() {
        work?.cancel()
        stopRecording()
        player.stop()
        candidate = nil
    }

    private func record() async {
        defer { busy = false }
        guard let owner, owner == PersonalCallVoice.owner else {
            status = "Unlock your journal first."
            return
        }
        status = "Requesting microphone access…"
        guard await AVAudioApplication.requestRecordPermission() else {
            status = "Allow microphone access in Settings to record your voice."
            return
        }
        let url = URL.temporaryDirectory.appending(path: "argo-enroll-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try Task.checkCancellation()
            status = "Preparing Pocket TTS…"
            _ = try await PocketCallSpeaker.shared.prepare()
            try Task.checkCancellation()
            guard owner == PersonalCallVoice.owner else { throw CancellationError() }
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            #endif
            let mic = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 24000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16
            ])
            recorder = mic
            mic.isMeteringEnabled = true
            guard mic.prepareToRecord() else { throw PersonalCallVoice.VoiceError.invalid }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            guard mic.record(forDuration: 10) else { throw PersonalCallVoice.VoiceError.invalid }
            var audible = 0
            for tick in 0..<100 {
                seconds = 10 - tick / 10
                try await Task.sleep(for: .milliseconds(100))
                if !mic.isRecording { break }
                mic.updateMeters()
                if mic.averagePower(forChannel: 0) > -45 { audible += 1 }
            }
            mic.stop()
            seconds = 0
            #if os(iOS)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            #endif
            guard audible >= 25 else { throw PersonalCallVoice.VoiceError.invalid }
            status = "Creating your voice on this device…"
            let voice = try await PocketCallSpeaker.shared.enroll(url)
            stopRecording()
            try? FileManager.default.removeItem(at: url)
            try Task.checkCancellation()
            status = "Preparing a synthetic preview…"
            let samples = try await PocketCallSpeaker.shared.render("Hello. What would you like to remember about today?", voice: voice)
            try Task.checkCancellation()
            guard owner == PersonalCallVoice.owner else { throw CancellationError() }
            status = "Playing your synthetic preview…"
            try await player.play(samples)
            try Task.checkCancellation()
            candidate = voice
            status = "Save this voice or record a new sample."
        } catch {
            stopRecording()
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
            status = "Couldn’t create a preview. Check the model download and record again in a quiet place."
        }
    }
}
