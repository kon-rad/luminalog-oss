import SwiftUI

/// Voice call screen with a compact transcript layout and shared appearance tokens.
struct VoiceCallView: View {

    @StateObject private var viewModel: VoiceCallViewModel
    @ObservedObject private var voicePreference = CallVoicePreference.shared
    private enum TranscriptTab: String, CaseIterable { case transcript = "Transcript", details = "Details" }
    @State private var transcriptTab: TranscriptTab = .transcript
    @State private var showVoicePicker = false

    /// "View transcript" after the call: the parent dismisses this cover
    /// and pushes the saved `.voice` chat.
    let onViewTranscript: (Chat) -> Void
    /// Called when the user has no credits so the caller can present the store.
    let onInsufficientCredits: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var services: AppServices

    /// Use the same theme as text and controls, including explicit light themes.
    private static var canvas: Color { Color.appBackground }

    init(
        voice: VoiceCallService,
        chats: ChatRepository,
        credits: CreditService,
        journalId: String? = nil,
        journalTitle: String? = nil,
        mirrorId: String? = nil,
        interview: LifeInterviewSitting? = nil,
        companion: JournalCompanion? = nil,
        onViewTranscript: @escaping (Chat) -> Void,
        onInsufficientCredits: (() -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: VoiceCallViewModel(voice: voice, chats: chats, credits: credits, journalId: journalId, journalTitle: journalTitle, mirrorId: mirrorId, interview: interview, companion: companion))
        self.onViewTranscript = onViewTranscript
        self.onInsufficientCredits = onInsufficientCredits
    }

    #if DEBUG
    /// Preview hook: render with a preconfigured view model.
    init(previewViewModel: VoiceCallViewModel) {
        _viewModel = StateObject(wrappedValue: previewViewModel)
        self.onViewTranscript = { _ in }
        self.onInsufficientCredits = nil
    }
    #endif

    var body: some View {
        ZStack {
            Self.canvas.ignoresSafeArea()

            switch viewModel.phase {
            case .connecting:
                connectingContent
            case .active:
                activeContent
            case .ended(let reason):
                endedContent(reason: reason)
            case .failed(let message):
                failedContent(message: message)
            case .insufficientCredits:
                // Handled via .onChange below; show nothing while dismissing.
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task {
            viewModel.onCallEnded = { [reconciler = services.userFactReconciler] chat, messages in
                guard
                      let episode = UserFactPlanner.episode(from: chat, messages: messages, requireSettled: false) else { return }
                Task { await reconciler?.extractNow(episode: episode) }
            }
            await viewModel.start()
        }
        .onDisappear {
            // Safety net: re-enable auto-lock even if the call ended abnormally.
            viewModel.releaseScreenWake()
        }
        .onChange(of: viewModel.phase) { _, phase in
            if case .insufficientCredits = phase {
                dismiss()
                onInsufficientCredits?()
            }
        }
        .sheet(isPresented: $showVoicePicker) {
            CallVoiceSelectionView(inCall: true)
                .presentationCornerRadius(CornerRadius.xLarge)
                .presentationBackground(Color.appBackground)
        }
    }

    // MARK: - Journal context label

    @ViewBuilder
    private var journalContextLabel: some View {
        if let title = viewModel.journalTitle {
            HStack(spacing: 4) {
                Image(systemName: "book.closed")
                    .font(.system(size: 10, weight: .semibold))
                Text("Context: \(title)")
                    .font(.captionText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(Color.accentText)
            .padding(.bottom, Spacing.xs)
        }
    }

    // MARK: - Connecting

    private var connectingContent: some View {
        VStack(spacing: Spacing.l) {
            BreathingOrb(state: .listening, dimmed: true)
            journalContextLabel
            // Spinner above the status so a long line wraps onto a second line
            // instead of being cut off beside it.
            VStack(spacing: Spacing.s) {
                ProgressView()
                    .tint(Color.accentWarm)
                Text(viewModel.connectingDetail ?? "Connecting…")
                    .font(.uiBody)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Spacing.l)
            .accessibilityElement(children: .combine)
        }
        // Fill the safe area so the orb/caption stay centered while the close
        // button anchors to the true top-right corner (not the middle-right
        // edge of the content-sized stack).
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            closeButton
                .padding(Spacing.m)
        }
        .overlay(alignment: .topLeading) {
            if viewModel.canChangeVoice {
                voiceButton
                    .disabled(true)
                    .padding(Spacing.m)
            }
        }
    }

    // MARK: - Active

    private var callHeader: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: Spacing.s) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.companion?.name ?? viewModel.journalTitle ?? "Argo Journal")
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: Spacing.s) {
                        Text(viewModel.durationText)
                            .monospacedDigit()
                            .accessibilityLabel("Call duration \(viewModel.durationText)")
                        Text("·")
                        Text(callStatusCaption)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                callMenu
            }
            .padding(.vertical, Spacing.xs)

            if let summary = voicePreference.sourceSummary {
                Text(summary)
                    .font(.caption2)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, Spacing.xs)
                    .accessibilityLabel(summary)
            }
        }
    }

    private var callStatusCaption: String {
        if voicePreference.unavailableVoice != nil { return "Reply paused" }
        if viewModel.speakingState == .thinking && voicePreference.renderingPersonal {
            return "Preparing My Voice…"
        }
        return viewModel.speakingState.caption
    }

    private var canUseDeviceVoice: Bool {
        guard voicePreference.allowsDeviceVoice else { return false }
        guard let person = viewModel.companion, !person.isUserClone else { return true }
        return SystemTextToSpeech.matchingVoice(for: person.resolvedCallVoice) != nil
    }

    private var activeContent: some View {
        VStack(spacing: 0) {
            callHeader
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)

            if let unavailable = voicePreference.unavailableVoice {
                VStack(spacing: Spacing.xs) {
                    Text(voicePreference.recoveryMessage ?? "\(unavailable.title) is unavailable. Reply paused.")
                        .font(.captionText)
                        .accessibilityAddTraits(.updatesFrequently)
                    HStack {
                        Button("Retry") { voicePreference.retryVoice() }
                        if canUseDeviceVoice {
                            Button("Use Device voice for this call") { voicePreference.useDeviceForCall() }
                        }
                    }
                    .buttonStyle(.bordered)
                }
            } else if let warming = voicePreference.warming {
                VStack(spacing: Spacing.xs) {
                    HStack {
                        ProgressView().tint(Color.callActionText)
                        Text("Preparing \(warming.title)…").font(.captionText).foregroundStyle(Color.textPrimary)
                    }
                    if canUseDeviceVoice {
                        Button {
                            voicePreference.useDeviceForCall()
                        } label: {
                            Text("Use Device voice for this call")
                                .font(.uiBody.weight(.semibold))
                                .foregroundStyle(Color.callActionText)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                    }
                }
            } else if voicePreference.deviceForCall {
                Text("Using Device voice for this call").font(.captionText).foregroundStyle(Color.textPrimary)
            }

            if let interview = viewModel.interview {
                interviewHeader(interview)
                    .padding(.top, Spacing.m)
            }

            if VoiceCreditPolicy.isEnabled && viewModel.lowCreditWarning {
                Label("Low on credits, call will end soon", systemImage: "exclamationmark.circle.fill")
                    .font(.captionText.weight(.medium))
                    .foregroundStyle(Color.callErrorText)
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, Spacing.xs)
                    .background(Capsule().fill(Color.cardBackground))
                    .padding(.top, Spacing.s)
                    .transition(.opacity)
            }

            switch viewModel.displayMode {
            case .animation:
                Spacer(minLength: Spacing.s)
                animationMode
                Spacer(minLength: Spacing.s)
            case .transcript:
                UnderlineTabs(options: TranscriptTab.allCases, selection: $transcriptTab, title: \.rawValue)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .padding(.horizontal, -Spacing.m)
                Group {
                    if transcriptTab == .details {
                        ConversationPromptDetailsView(messages: viewModel.transcript)
                    } else {
                        transcriptMode
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            #if os(visionOS)
            EnterJournalSpace(content: .call(viewModel, viewModel.companion ?? .argo))
            #endif
            controls
                .padding(.top, Spacing.s)
                .padding(.bottom, Spacing.xs)
        }
        .padding(.horizontal, Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Life Story Interview

    /// Section name and the question being asked, so the user can read it again
    /// while they think.
    private func interviewHeader(_ interview: LifeInterviewSitting) -> some View {
        VStack(spacing: Spacing.s) {
            Text("Life story · \(interview.section.title)")
                .font(.captionText.weight(.medium))
                .foregroundStyle(Color.accentText)

            if viewModel.interviewSectionComplete {
                Text("That's the end of this part. You can end the call when you're ready.")
                    .font(.uiBody)
                    .foregroundStyle(Color.textPrimary)
                    .multilineTextAlignment(.center)
            } else if let item = viewModel.interviewItem {
                VStack(spacing: Spacing.xs) {
                    Text(item.question)
                        .font(.uiBody)
                        .foregroundStyle(Color.textPrimary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: Spacing.s) {
                        if let position = viewModel.interviewPositionText {
                            Text(position)
                        }
                        Text("Say \u{201C}skip\u{201D} to move on")
                    }
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                }
                .padding(Spacing.m)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                        .fill(Color.cardBackground)
                )
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Current question: \(item.question)")
            }
        }
        .animation(.easeInOut(duration: 0.25), value: viewModel.interviewItemKey)
    }

    private var animationMode: some View {
        VStack(spacing: Spacing.xl) {
            if let person = viewModel.companion {
                PersonaOrb(person: person, model: viewModel)
                    .frame(maxWidth: 270, maxHeight: 270)
                #if os(iOS)
                if let service = viewModel.videoService, !person.isUserClone,
                   ["original", "public_domain"].contains(person.kind) {
                    VideoTierControl(video: service.video, check: service.checkVideoPrice)
                }
                #endif
            } else {
                VoiceWavelengthView(
                    state: viewModel.speakingState,
                    audioLevel: viewModel.audioLevel,
                    waveformSamples: viewModel.waveformSamples,
                    activeSource: viewModel.activeWaveformSource
                )
            }

            VStack(spacing: Spacing.s) {
                Text(callStatusCaption)
                    .font(.promptQuote)
                    .foregroundStyle(Color.textPrimary)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.25), value: viewModel.speakingState)

                if let partial = viewModel.assistantPartial {
                    Text(partial)
                        .font(.uiBody)
                        .foregroundStyle(Color.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, Spacing.l)
                        .transition(.opacity)
                }
            }
            .frame(minHeight: 96, alignment: .top)
        }
    }

    private var transcriptMode: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Spacing.s) {
                    ForEach(viewModel.transcript) { message in
                        MessageBubble(text: message.text, role: message.role)
                    }
                    if let partial = viewModel.assistantPartial {
                        MessageBubble(text: partial, role: .assistant, isStreaming: true)
                    }
                    Color.clear.frame(height: 1).id("voice-bottom")
                }
                .padding(.vertical, Spacing.s)
            }
            .onChange(of: viewModel.transcript.count) {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("voice-bottom", anchor: .bottom)
                }
            }
            .onChange(of: viewModel.assistantPartial) {
                proxy.scrollTo("voice-bottom", anchor: .bottom)
            }
        }
    }

    private var callMenu: some View {
        Menu {
            Button {
                transcriptTab = .details
                viewModel.displayMode = .transcript
            } label: {
                Label("Prompt details", systemImage: "list.bullet")
            }
            if viewModel.canChangeVoice {
                Button { showVoicePicker = true } label: {
                    Label("Call voice", systemImage: "waveform")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(Color.textPrimary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Call options")
    }

    /// One row leaves the transcript the remaining height of the screen.
    private var controls: some View {
        HStack(spacing: Spacing.m) {
            controlButton(
                systemImage: viewModel.isMuted ? "mic.slash.fill" : "mic.fill",
                label: viewModel.isMuted ? "Unmute" : "Mute",
                isActive: viewModel.isMuted
            ) { viewModel.toggleMute() }

            #if !os(visionOS)
            controlButton(
                systemImage: viewModel.isSpeakerOn ? "speaker.wave.2.fill" : "speaker.fill",
                label: viewModel.isSpeakerOn ? "Switch to earpiece" : "Switch to speaker",
                isActive: viewModel.isSpeakerOn
            ) { viewModel.toggleSpeaker() }
            #endif

            controlButton(
                systemImage: viewModel.displayMode == .animation ? "text.bubble" : "waveform",
                label: viewModel.displayMode == .animation ? "Show transcript" : "Show wavelength",
                isActive: viewModel.displayMode == .transcript
            ) {
                withAnimation(.easeInOut(duration: 0.2)) { viewModel.toggleDisplayMode() }
            }

            Button {
                Task { await viewModel.endCall() }
            } label: {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.onRecord)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color.record))
            }
            .argoPlainButton(Capsule())
            .accessibilityLabel("End call")
        }
        .frame(maxWidth: .infinity)
    }

    private func controlButton(
        systemImage: String,
        label: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(isActive ? Color.onAccent : Color.textPrimary)
                .frame(width: 48, height: 48)
                .background(
                    Circle().fill(isActive ? Color.accentWarm : Color.cardBackground)
                        .overlay(Circle().strokeBorder(isActive ? Color.accentWarm : Color.callControlOutline, lineWidth: 1.5))
                )
        }
        .argoPlainButton(Capsule())
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: - Ended

    private func endedContent(reason: String?) -> some View {
        VStack(spacing: Spacing.l) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Color.accentText)

            VStack(spacing: Spacing.s) {
                Text(viewModel.interview == nil ? "Call ended" : (viewModel.interviewSectionComplete ? "Section complete" : "Saved"))
                    .font(.journalTitle)
                    .foregroundStyle(Color.textPrimary)
                Text(viewModel.chat?.isTemporary == true ? "Temporary call ended. No transcript or recording saved." : reason ?? (viewModel.interview == nil
                    ? "Your conversation was saved to Chats."
                    : (viewModel.interviewSectionComplete
                        ? "This part of your life story is saved."
                        : "You can pick this part up where you left off.")))
                    .font(.uiBody)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                if viewModel.elapsedSeconds > 0 {
                    Text("Duration \(viewModel.durationText)")
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)
                }
            }

            VStack(spacing: Spacing.s) {
                if VoiceCreditPolicy.isEnabled && viewModel.outOfCredits {
                    Button {
                        dismiss()
                        onInsufficientCredits?()
                    } label: {
                        Text("Top up credits")
                            .font(.uiBody.weight(.semibold))
                            .foregroundStyle(Color.onAccent)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(
                                RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                                    .fill(Color.accentWarm)
                            )
                    }
                    .argoPlainButton()
                }

                if let chat = viewModel.chat, !chat.isTemporary {
                    Button {
                        onViewTranscript(chat)
                    } label: {
                        Text("View transcript")
                            .font(.uiBody.weight(.semibold))
                            .foregroundStyle(Color.onAccent)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(
                                RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                                    .fill(Color.accentWarm)
                            )
                    }
                    .argoPlainButton()
                }

                Button {
                    dismiss()
                } label: {
                    Text("Done")
                        .font(.uiBody.weight(.semibold))
                        .foregroundStyle(Color.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(
                            RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                                .fill(Color.cardBackground)
                                .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                                    .strokeBorder(Color.callControlOutline, lineWidth: 1.5))
                        )
                }
                .argoPlainButton()
            }
            .padding(.horizontal, Spacing.xl)
        }
        .padding(Spacing.l)
    }

    // MARK: - Failed

    private func failedContent(message: String) -> some View {
        VStack(spacing: Spacing.l) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Color.callErrorText)

            VStack(spacing: Spacing.s) {
                Text("Call failed")
                    .font(.journalTitle)
                    .foregroundStyle(Color.textPrimary)
                Text(message)
                    .font(.uiBody)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
            }

            Button {
                dismiss()
            } label: {
                Text("Close")
                    .font(.uiBody.weight(.semibold))
                    .foregroundStyle(Color.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(
                        RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                            .fill(Color.cardBackground)
                            .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous)
                                .strokeBorder(Color.callControlOutline, lineWidth: 1.5))
                    )
            }
            .argoPlainButton()
            .padding(.horizontal, Spacing.xl)
        }
        .padding(Spacing.l)
    }

    private var closeButton: some View {
        Button {
            Task { await viewModel.endCall() }
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.textSecondary)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.cardBackground)
                    .overlay(Circle().strokeBorder(Color.callControlOutline, lineWidth: 1.5)))
        }
        .argoPlainButton(Capsule())
        .accessibilityLabel("Cancel call")
    }

    private var voiceButton: some View {
        Button {
            showVoicePicker = true
        } label: {
            Label("Voice", systemImage: "waveform")
                .font(.captionText.weight(.semibold))
                .foregroundStyle(Color.textPrimary)
                .frame(minWidth: 76, minHeight: 44)
                .background(Capsule().fill(Color.cardBackground)
                    .overlay(Capsule().strokeBorder(Color.callControlOutline, lineWidth: 1.5)))
        }
        .argoPlainButton(Capsule())
        .accessibilityLabel("Call voice, \(voicePreference.effective?.title ?? voicePreference.selected.title)")
        .accessibilityHint("Choose the voice for the next reply")
    }
}

// MARK: - Voice wavelength

/// Real-time audio waveform visualization for active voice calls.
/// Renders the actual picked-up microphone PCM waveform or assistant playback
/// PCM waveform directly (no synthetic sine-wave carrier), resting flat when
/// silent so the wave faithfully reflects live audio energy and contour.
struct VoiceWavelengthView: View {

    let state: VoiceCallViewModel.SpeakingState
    var audioLevel: CGFloat = 0
    var waveformSamples: [CGFloat] = []
    var activeSource: VoiceCallViewModel.WaveformSource = .none
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let tint = Self.tint(for: state, activeSource: activeSource)
        let clampedLevel = Double(max(0, min(1, audioLevel)))
        let auraOpacity = state == .thinking ? 0.20 : (0.06 + clampedLevel * 0.34)

        ZStack {
            // Soft ambient aura behind the waveform, scaling with live audio energy.
            Ellipse()
                .fill(
                    RadialGradient(
                        colors: [tint.opacity(auraOpacity), tint.opacity(0.0)],
                        center: .center,
                        startRadius: 10,
                        endRadius: 140
                    )
                )
                .frame(width: 280, height: 160)
                .scaleEffect(0.90 + clampedLevel * 0.28)
                .blur(radius: 18)

            Canvas { context, size in
                let midY = size.height / 2
                let width = size.width
                let maxAmplitude = size.height * 0.44
                let samples = waveformSamples
                let count = samples.count

                // Subtle resting baseline so silence reads cleanly.
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: midY))
                baseline.addLine(to: CGPoint(x: width, y: midY))
                context.stroke(
                    baseline,
                    with: .color(tint.opacity(0.22)),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
                )

                guard count >= 2 else { return }

                let stepX = width / CGFloat(count - 1)
                var points: [CGPoint] = []
                var upperPoints: [CGPoint] = []
                var lowerPoints: [CGPoint] = []
                points.reserveCapacity(count)
                upperPoints.reserveCapacity(count)
                lowerPoints.reserveCapacity(count)

                for index in 0..<count {
                    let x = CGFloat(index) * stepX
                    let progress = Double(index) / Double(count - 1)
                    // Smooth window tapers both ends cleanly to the center line.
                    let window = CGFloat(pow(sin(progress * .pi), 0.7))
                    let sample = max(-1, min(1, samples[index]))
                    let displacement = sample * maxAmplitude * window
                    points.append(CGPoint(x: x, y: midY - displacement))

                    let absDisp = abs(displacement)
                    upperPoints.append(CGPoint(x: x, y: midY - absDisp))
                    lowerPoints.append(CGPoint(x: x, y: midY + absDisp))
                }

                // Soft mirrored energy ribbon behind the live waveform trace.
                if clampedLevel > 0.005 {
                    var ribbon = Path()
                    ribbon.move(to: upperPoints[0])
                    for point in upperPoints.dropFirst() {
                        ribbon.addLine(to: point)
                    }
                    for point in lowerPoints.reversed() {
                        ribbon.addLine(to: point)
                    }
                    ribbon.closeSubpath()
                    context.fill(ribbon, with: .color(tint.opacity(0.14)))
                }

                // Primary oscilloscope trace smoothed via quadratic midpoints.
                let wavePath = Self.smoothedPath(through: points)
                context.stroke(
                    wavePath,
                    with: .color(tint.opacity(0.28)),
                    style: StrokeStyle(lineWidth: 6.5, lineCap: .round, lineJoin: .round)
                )
                context.stroke(
                    wavePath,
                    with: .color(tint.opacity(0.96)),
                    style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
                )
            }
            .frame(height: 180)
            .animation(reduceMotion ? nil : .linear(duration: 0.033), value: waveformSamples)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 220)
        .animation(.easeOut(duration: 0.15), value: tint)
        .accessibilityHidden(true)
    }

    private static func smoothedPath(through points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else {
            for point in points.dropFirst() { path.addLine(to: point) }
            return path
        }
        for index in 1..<(points.count - 1) {
            let current = points[index]
            let next = points[index + 1]
            let midpoint = CGPoint(x: (current.x + next.x) / 2, y: (current.y + next.y) / 2)
            path.addQuadCurve(to: midpoint, control: current)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    private static func tint(
        for state: VoiceCallViewModel.SpeakingState,
        activeSource: VoiceCallViewModel.WaveformSource
    ) -> Color {
        switch activeSource {
        case .user:
            return .tintVoice
        case .assistant:
            return .accentWarm
        case .none:
            return state == .userSpeaking ? .tintVoice : .accentWarm
        }
    }
}

// MARK: - Breathing orb

/// Calming audio-reactive orb: concentric rings breathe via a sine wave whose
/// speed/amplitude follow the call state, tinted by who is speaking.
struct BreathingOrb: View {

    let state: VoiceCallViewModel.SpeakingState
    var dimmed = false

    var body: some View {
        TimelineView(.animation) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            let params = Self.params(for: state)

            ZStack {
                ForEach(0..<3, id: \.self) { ring in
                    let phase = Double(ring) * 0.9
                    let scale = 1 + params.amplitude * sin(time * params.speed + phase)
                    Circle()
                        .fill(params.tint.opacity((0.22 - Double(ring) * 0.06) * (dimmed ? 0.5 : 1)))
                        .frame(width: 170 + CGFloat(ring) * 56, height: 170 + CGFloat(ring) * 56)
                        .scaleEffect(scale)
                }

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                params.tint.opacity(dimmed ? 0.5 : 0.95),
                                params.tint.opacity(dimmed ? 0.25 : 0.55)
                            ],
                            center: .center,
                            startRadius: 8,
                            endRadius: 80
                        )
                    )
                    .frame(width: 150, height: 150)
                    .scaleEffect(1 + params.amplitude * 0.6 * sin(time * params.speed))
                    .shadow(color: params.tint.opacity(dimmed ? 0.15 : 0.45), radius: 40) // fixed: orb glow on the always-dark live canvas
            }
        }
        .frame(width: 300, height: 300)
        .animation(.easeInOut(duration: 0.4), value: state)
        .accessibilityHidden(true)
    }

    private static func params(
        for state: VoiceCallViewModel.SpeakingState
    ) -> (speed: Double, amplitude: Double, tint: Color) {
        switch state {
        case .listening:
            // Gentle resting pulse.
            return (1.6, 0.035, .accentWarm)
        case .thinking, .searchingWeb:
            // Quick, tight shimmer.
            return (5.0, 0.02, .accentWarm)
        case .assistantSpeaking:
            // Stronger, talkative swell.
            return (3.2, 0.08, .accentWarm)
        case .userSpeaking:
            // Distinct tint while the user holds the floor.
            return (3.0, 0.06, .tintVoice)
        }
    }
}

// MARK: - Previews

#if DEBUG

#Preview("Connecting") {
    VoiceCallPreview(configure: { vm in
        vm.setPreviewState(phase: .connecting)
    })
}

#Preview("Active, animation") {
    VoiceCallPreview(configure: { vm in
        vm.setPreviewState(
            phase: .active,
            speakingState: .assistantSpeaking,
            assistantPartial: "You wrote this morning about wanting margin before the rush…",
            elapsedSeconds: 83
        )
    })
}

#Preview("Active, transcript") {
    VoiceCallPreview(configure: { vm in
        vm.setPreviewState(
            phase: .active,
            speakingState: .listening,
            transcript: MockData.chatMessages["demo-chat-02"] ?? [],
            elapsedSeconds: 247,
            displayMode: .transcript
        )
    })
}

#Preview("Ended") {
    VoiceCallPreview(configure: { vm in
        vm.setPreviewState(phase: .ended(reason: "Talk soon, I'll be here."), elapsedSeconds: 312)
    })
}

#Preview("Failed") {
    VoiceCallPreview(configure: { vm in
        vm.setPreviewState(phase: .failed(message: "Voice calls aren't available yet in this build."))
    })
}

private struct VoiceCallPreview: View {
    let configure: (VoiceCallViewModel) -> Void

    var body: some View {
        let repository = MockChatRepository()
        let viewModel = VoiceCallViewModel(
            voice: MockVoiceCallService(chats: repository),
            chats: repository,
            credits: MockCreditService()
        )
        viewModel.disableStartForPreviews()
        configure(viewModel)
        return VoiceCallView(previewViewModel: viewModel)
            .environmentObject(AppServices.mocks())
    }
}

#endif

private struct RenderedPortrait: View {
    @ObservedObject var video: PersonaVideo
    var body: some View {
        if let frame = video.frame {
            Image(uiImage: frame).resizable().scaledToFill()
        }
    }
}

struct PersonaOrb: View {
    let person: JournalCompanion
    @ObservedObject var model: VoiceCallViewModel
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let speaking = model.activeWaveformSource == .assistant
        let power: CGFloat = speaking && !reduce ? model.audioLevel : 0
        let tint = speaking ? Color.accentWarm : Color.cyan
        ZStack {
            Circle().fill(tint.opacity(0.28)).blur(radius: 18)
                .scaleEffect(0.85 + power * 0.24)
            Circle().stroke(tint.opacity(0.5), lineWidth: 2)
                .scaleEffect(0.83 + power * 0.17)
            // Only the assistant's output drives the portrait ring.
            if speaking && !reduce {
                let samples = model.waveformSamples
                Canvas { context, size in
                    guard !samples.isEmpty else { return }
                    let radius = min(size.width, size.height) / 2
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    var rays = Path()
                    for (index, sample) in samples.enumerated() {
                        let angle = CGFloat(index) * 2 * .pi / CGFloat(samples.count)
                        let dx = cos(angle) * radius
                        let dy = sin(angle) * radius
                        let length = 0.845 + 0.14 * min(1, abs(sample) * 2.5)
                        rays.move(to: CGPoint(x: center.x + dx * 0.80, y: center.y + dy * 0.80))
                        rays.addLine(to: CGPoint(x: center.x + dx * length, y: center.y + dy * length))
                    }
                    context.stroke(rays, with: .color(tint.opacity(0.9)),
                                   style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }.allowsHitTesting(false)
            }
            let animate = !reduce && !person.isUserClone && ["original", "public_domain"].contains(person.kind)
            PersonaPhoto(person: person, fullSize: person.gallery.first, mouthLevel: animate ? power : nil)
                .overlay {
                    if animate, let service = model.videoService {
                        RenderedPortrait(video: service.video)
                    }
                }
                .clipShape(Circle())
                .overlay(Circle().stroke(LinearGradient(colors: [.white, tint, tint.opacity(0.35)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 3))
                .shadow(color: tint, radius: 8 + power * 20)
                .scaleEffect(0.77)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(person.name), \(model.speakingState.caption)")
    }
}
