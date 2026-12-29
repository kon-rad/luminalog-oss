import AVFoundation
import SwiftUI

private enum StoryTab: String, CaseIterable { case story = "Story", interviews = "Interviews" }
private enum PartTab: String, CaseIterable { case passage = "Passage", transcript = "Transcript", recording = "Recording" }

private struct PartRoute: Hashable {
    let interviewId: String
    let sectionKey: String
    var initialTab: PartTab = .passage
    var sourceMessageId: String?
}

struct LifeStoryView: View {
    @StateObject private var viewModel: LifeStoryViewModel
    let services: AppServices
    @State private var tab = StoryTab.story
    @State private var interviewId: String?
    @State private var part: PartRoute?
    @State private var deleting: LifeInterview?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(services: AppServices) {
        self.services = services
        _viewModel = StateObject(wrappedValue: services.lifeStoryReader())
    }

    #if DEBUG
    fileprivate init(services: AppServices, screenshotModel: LifeStoryViewModel, tab: StoryTab) {
        self.services = services
        _viewModel = StateObject(wrappedValue: screenshotModel)
        _tab = State(initialValue: tab)
    }
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading))
                    : AnyLayout(HStackLayout())
                layout {
                    Text("Life story").font(.journalTitle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                    Button { interviewId = viewModel.newInterviewId() } label: {
                        Label("New interview", systemImage: "plus")
                            .font(.captionText.weight(.semibold))
                            .padding(.horizontal, Spacing.m).frame(minHeight: 44)
                            .background(Color.accentWarm, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
                            .foregroundStyle(Color.onAccent)
                    }
                    .argoPlainButton()
                    .disabled(viewModel.script == nil)
                }
                storyTabs(StoryTab.allCases, selection: $tab)
                Divider()
                if tab == .story { story } else { interviews }
                if let error = viewModel.loadError {
                    Text(error).font(.captionText).foregroundStyle(Color.textSecondary)
                    Button("Retry interview questions") { Task { await viewModel.reloadScript() } }
                }
                if let error = viewModel.deleteError {
                    Text(error).font(.captionText).foregroundStyle(Color.textSecondary)
                }
            }
            .padding(Spacing.screenMargin)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(Color.textPrimary)
        .tint(Color.accentText)
        .background(Color.appBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $interviewId) { id in
            LifeInterviewDetailView(viewModel: viewModel, services: services, interviewId: id, showStory: showStory)
        }
        .navigationDestination(item: $part) { route in
            LifePartView(viewModel: viewModel, services: services, route: route, showStory: showStory)
        }
        .modifier(DeleteInterviewConfirmation(target: $deleting, viewModel: viewModel))
        .task { await viewModel.start() }
    }

    private func showStory() {
        tab = .story
        part = nil
        interviewId = nil
    }

    private var completedInterviews: [LifeInterview] {
        viewModel.interviews.filter { interview in
            viewModel.completedStories[interview.id] != nil ||
                viewModel.failedStoryIDs.contains(interview.id) ||
                viewModel.generatingStoryIDs.contains(interview.id) ||
                viewModel.script.map { interview.isComplete(in: $0) } == true
        }
    }

    @ViewBuilder private var story: some View {
        Text("Your life story, drawn from the interviews you record.")
            .font(.uiBody).foregroundStyle(Color.textSecondary)

        ForEach(completedInterviews) { interview in
            Divider()
            completedStory(interview)
        }

        if viewModel.passages.isEmpty {
            if completedInterviews.isEmpty {
                if viewModel.isLoadingPassages {
                    ProgressView("Loading your story").frame(maxWidth: .infinity)
                } else {
                    Text("Your first passage will appear here after you finish an interview part.")
                        .font(.journalBody).foregroundStyle(Color.textSecondary)
                }
            }
        } else {
            Divider()
            Text("Interview passages").font(.sectionHeader).accessibilityAddTraits(.isHeader)
            if viewModel.isEditingStory {
                ProgressView("Updating passages").frame(maxWidth: .infinity).font(.captionText).tint(Color.accentWarm)
            }
            ForEach(viewModel.interviews) { interview in
                let passages = viewModel.passages.filter { $0.interviewId == interview.id }
                if !passages.isEmpty {
                    if viewModel.completedStories[interview.id] != nil {
                        DisclosureGroup("Interview \(interview.number) · Read individual parts") {
                            VStack(alignment: .leading, spacing: Spacing.m) {
                                ForEach(passages) { passage in passageExcerpt(passage) }
                            }.padding(.vertical, Spacing.s)
                        }
                    } else {
                        Text("Interview \(interview.number)").font(.captionText.weight(.semibold))
                            .foregroundStyle(Color.textSecondary)
                        ForEach(passages) { passage in passageExcerpt(passage) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func completedStory(_ interview: LifeInterview) -> some View {
        Text("Interview \(interview.number) · \(interview.lastActivityAt.formatted(date: .abbreviated, time: .omitted))")
            .font(.captionText.weight(.semibold)).foregroundStyle(Color.textSecondary)
        if let completed = viewModel.completedStories[interview.id] {
            Text(completed.title).font(.journalDetailTitle)
                .textSelection(.enabled).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("completed-interview-title")
            ForEach(Array(completed.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                storyParagraph(paragraph)
            }
            Button {
                interviewId = interview.id
            } label: {
                Label("Open interview", systemImage: "mic")
                    .font(.captionText.weight(.semibold)).foregroundStyle(Color.accentText).frame(minHeight: 44)
            }.accessibilityLabel("Open interview \(interview.number)")
        }

        if viewModel.failedStoryIDs.contains(interview.id) {
            Text(viewModel.completedStories[interview.id] == nil
                 ? "Your interview is complete. Its story couldn’t be prepared."
                 : "The latest changes couldn’t be added to this story.")
                .font(.journalBody)
            Button("Retry story") { viewModel.retryStory(interviewId: interview.id) }
                .foregroundStyle(Color.accentText).frame(minHeight: 44)
                .accessibilityLabel("Retry story for interview \(interview.number)")
        } else if viewModel.generatingStoryIDs.contains(interview.id) {
            ProgressView("Writing your interview story…").frame(maxWidth: .infinity).font(.uiBody).tint(Color.accentWarm)
        } else if viewModel.completedStories[interview.id] == nil {
            ProgressView("Loading your completed interview…").frame(maxWidth: .infinity).font(.uiBody).tint(Color.accentWarm)
        }
    }

    @ViewBuilder private func passageExcerpt(_ passage: LifeStoryPassage) -> some View {
        Button {
            part = PartRoute(interviewId: passage.interviewId, sectionKey: passage.sectionKey)
        } label: {
            Text(passage.title).font(.journalDetailTitle)
                .foregroundStyle(Color.textPrimary).accessibilityAddTraits(.isHeader)
        }
        if let edited = passage.editedParagraphs {
            ForEach(Array(edited.enumerated()), id: \.offset) { _, text in storyParagraph(text) }
            sourceLink(passage)
        } else {
            ForEach(passage.sources, id: \.messageId) { source in
                storyParagraph(source.text)
                sourceLink(passage, messageId: source.messageId)
            }
        }
    }

    private func sourceLink(_ passage: LifeStoryPassage, messageId: String? = nil) -> some View {
        Button {
            part = PartRoute(interviewId: passage.interviewId, sectionKey: passage.sectionKey,
                             initialTab: .transcript, sourceMessageId: messageId)
        } label: {
            Label("\(sectionTitle(viewModel, interviewId: passage.interviewId, key: passage.sectionKey)) · Interview \(viewModel.interview(id: passage.interviewId).number)", systemImage: "mic")
                .font(.captionText.weight(.semibold)).frame(minHeight: 44)
        }.accessibilityHint("Open the source in the interview transcript")
    }

    @ViewBuilder private var interviews: some View {
        if viewModel.interviews.isEmpty {
            Text("Your interviews will appear here after your first sitting.")
                .font(.journalBody).foregroundStyle(Color.textSecondary)
        } else {
            VStack(spacing: 0) {
                ForEach(viewModel.interviews) { interview in
                    HStack(spacing: Spacing.xs) {
                        Button { interviewId = interview.id } label: {
                            VStack(alignment: .leading, spacing: Spacing.xs) {
                                Text("Interview \(interview.number)").font(.journalDetailTitle)
                                Text(interviewSummary(interview, script: viewModel.script))
                                    .font(.captionText).foregroundStyle(Color.textSecondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        Menu {
                            Button("Delete interview", systemImage: "trash", role: .destructive) { deleting = interview }
                        } label: {
                            Image(systemName: "ellipsis").frame(width: 44, height: 44)
                        }.accessibilityLabel("Options for interview \(interview.number)")
                    }
                    .padding(Spacing.m)
                    if interview.id != viewModel.interviews.last?.id { Divider() }
                }
            }
            .argoPlainButton()
            .modifier(StoryCard())
        }
    }
}

private struct DeleteInterviewConfirmation: ViewModifier {
    @Binding var target: LifeInterview?
    @ObservedObject var viewModel: LifeStoryViewModel
    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete Interview \(target?.number ?? 0)?",
            isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
            titleVisibility: .visible, presenting: target
        ) { interview in
            Button("Delete interview", role: .destructive) { Task { _ = await viewModel.delete(interview) } }
            Button("Cancel", role: .cancel) {}
        } message: { interview in
            Text("This removes \(interview.sittings.count) \(interview.sittings.count == 1 ? "sitting" : "sittings") from the interview started \(interview.startedAt.formatted(date: .long, time: .omitted)), including transcripts and recordings. Your life story will update.")
        }
    }
}

private func interviewSummary(_ interview: LifeInterview, script: LifeInterviewScript?) -> String {
    let date = interview.startedAt.formatted(date: .abbreviated, time: .omitted)
    guard let script else { return date }
    return "\(date) · \(interview.completedSections(in: script)) of \(script.sections.count) parts complete"
}

@MainActor
private func sectionTitle(_ vm: LifeStoryViewModel, interviewId: String, key: String) -> String {
    if let title = vm.script?.section(key)?.title { return title }
    if let title = vm.interview(id: interviewId).sittings(for: key).first?.title,
       title.hasPrefix("Life story: ") { return String(title.dropFirst("Life story: ".count)) }
    return "Part \(key)"
}

private struct StoryCard: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous)
        content.background(Color.cardBackground, in: shape).overlay(shape.strokeBorder(Color.line, lineWidth: 1))
    }
}

@MainActor
private func storyParagraph(_ text: String) -> some View {
    Text(text).font(.journalBody).lineSpacing(4)
        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
}

@MainActor
private func storyTabs<T: RawRepresentable & Hashable>(_ options: [T], selection: Binding<T>) -> some View where T.RawValue == String {
    ViewThatFits(in: .horizontal) {
        HStack(spacing: Spacing.xs) { storyTabButtons(options, selection: selection) }
        VStack(alignment: .leading, spacing: 0) { storyTabButtons(options, selection: selection) }
    }
}

@MainActor
private func storyTabButtons<T: RawRepresentable & Hashable>(_ options: [T], selection: Binding<T>) -> some View where T.RawValue == String {
    ForEach(options, id: \.self) { option in
        let active = selection.wrappedValue == option
        Button { selection.wrappedValue = option } label: {
            Text(option.rawValue).font(.captionText.weight(active ? .semibold : .regular))
                .fixedSize().padding(.horizontal, Spacing.m).padding(.vertical, Spacing.s)
                .foregroundStyle(active ? Color.appBackground : Color.textSecondary)
                .background(active ? Color.textPrimary : Color.clear, in: RoundedRectangle(cornerRadius: CornerRadius.small))
                .frame(minHeight: 44).contentShape(Rectangle())
        }.argoPlainButton(RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)).accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct LifeInterviewDetailView: View {
    @ObservedObject var viewModel: LifeStoryViewModel
    let services: AppServices
    let interviewId: String
    let showStory: () -> Void

    @State private var part: PartRoute?
    @State private var requestedSection: LifeInterviewSection?
    private var interview: LifeInterview { viewModel.interview(id: interviewId) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                Text("Interview \(interview.number)").font(.journalTitle).accessibilityAddTraits(.isHeader)
                if let script = viewModel.script {
                    Text(interviewSummary(interview, script: script)).font(.captionText).foregroundStyle(Color.textSecondary)
                    ProgressView(value: Double(interview.completedSections(in: script)), total: Double(max(script.sections.count, 1)))
                        .tint(Color.accentWarm)
                }
                VStack(spacing: 0) {
                    ForEach(keys, id: \.self) { key in
                        sectionRow(key)
                        if key != keys.last { Divider() }
                    }
                }.modifier(StoryCard())
                if let error = viewModel.loadError {
                    Text(error).font(.captionText).foregroundStyle(Color.textSecondary)
                    Button("Retry interview questions") { Task { await viewModel.reloadScript() } }
                }
            }.padding(Spacing.screenMargin)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Color.textPrimary)
        .background(Color.appBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $part) { route in
            LifePartView(viewModel: viewModel, services: services, route: route, showStory: showStory)
        }
        .modifier(InterviewCallLauncher(section: $requestedSection, interview: interview, services: services) { section in
            part = PartRoute(interviewId: interviewId, sectionKey: section.key, initialTab: .transcript)
        })
    }

    private var keys: [String] {
        let scripted = viewModel.script?.sections.map(\.key) ?? []
        let saved = Set(interview.sittings.compactMap(\.interviewSection))
        return scripted + saved.subtracting(scripted).sorted()
    }

    private func sectionRow(_ key: String) -> some View {
        let progress = interview.progress(for: key)
        let section = viewModel.script?.section(key)
        let hasSaved = !interview.sittings(for: key).isEmpty
        let action: String = switch progress {
        case .notStarted: "Start"
        case .inProgress: section == nil ? "Read" : "Resume"
        case .done: "Read"
        }
        return HStack(spacing: Spacing.s) {
            Text(String(format: "%02d", (keys.firstIndex(of: key) ?? 0) + 1))
                .font(.captionText).foregroundStyle(Color.textSecondary)
            Button {
                if hasSaved { openPart(key) } else { requestedSection = section }
            } label: {
                Text(sectionTitle(viewModel, interviewId: interviewId, key: key))
                    .font(.journalBody.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            Button {
                if progress == .done || section == nil { openPart(key) } else { requestedSection = section }
            } label: {
                HStack(spacing: 2) {
                    Text(action)
                    Image(systemName: "chevron.right")
                }.font(.captionText.weight(.semibold)).foregroundStyle(Color.accentText)
                    .frame(minWidth: 44, minHeight: 44)
            }.accessibilityLabel("\(action) \(sectionTitle(viewModel, interviewId: interviewId, key: key))")
        }.argoPlainButton().padding(.horizontal, Spacing.m).padding(.vertical, Spacing.xs)
    }

    private func openPart(_ key: String) {
        part = PartRoute(interviewId: interviewId, sectionKey: key,
                         initialTab: interview.progress(for: key) == .done ? .passage : .transcript)
    }
}

private struct InterviewCallLauncher: ViewModifier {
    @Binding var section: LifeInterviewSection?
    let interview: LifeInterview
    let services: AppServices
    let transcript: (LifeInterviewSection) -> Void
    @State private var active: LifeInterviewSection?
    @State private var afterDismiss: LifeInterviewSection?
    @State private var showCredits = false

    func body(content: Content) -> some View {
        content.alert(section?.sensitive == true ? "This part asks about hard times" : "Start a recorded interview?",
                      isPresented: Binding(get: { section != nil }, set: { if !$0 { section = nil } }), presenting: section) { selected in
            Button("Start recording") { active = selected }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Your speech is transcribed on this device. Interview text goes to the AI interviewer. Both voices are recorded and saved with your interview. You can say “skip” or end the call at any time.")
        }
        .fullScreenCover(item: $active, onDismiss: {
            if let selected = afterDismiss { afterDismiss = nil; transcript(selected) }
        }) { section in
            VoiceCallView(voice: services.voice, chats: services.chats, credits: services.credits,
                          interview: interview.sitting(for: section), onViewTranscript: { _ in
                afterDismiss = section
                active = nil
            }, onInsufficientCredits: {
                if VoiceCreditPolicy.isEnabled { showCredits = true }
            })
        }
        .sheet(isPresented: $showCredits) {
            if VoiceCreditPolicy.isEnabled { CreditsView(credits: services.credits) }
        }
    }
}

private struct LifePartView: View {
    @ObservedObject var viewModel: LifeStoryViewModel
    let services: AppServices
    let route: PartRoute
    let showStory: () -> Void
    @State private var tab: PartTab
    @State private var requestedSection: LifeInterviewSection?
    @State private var playingSitting: String?

    init(viewModel: LifeStoryViewModel, services: AppServices, route: PartRoute, showStory: @escaping () -> Void) {
        self.viewModel = viewModel
        self.services = services
        self.route = route
        self.showStory = showStory
        _tab = State(initialValue: route.initialTab)
    }

    private var interview: LifeInterview { viewModel.interview(id: route.interviewId) }
    private var sittings: [Chat] { interview.sittings(for: route.sectionKey) }

    private var sourceVisible: Bool {
        guard tab == .transcript, let target = route.sourceMessageId else { return false }
        return sittings.contains { sitting in
            viewModel.messages(for: sitting.id)?.contains { $0.id == target } == true
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    Text(sectionTitle(viewModel, interviewId: route.interviewId, key: route.sectionKey))
                        .font(.journalTitle).accessibilityAddTraits(.isHeader)
                    storyTabs(PartTab.allCases, selection: $tab)
                    Divider()
                    switch tab {
                    case .passage: passage
                    case .transcript, .recording:
                        ForEach(Array(sittings.enumerated()), id: \.element.id) { index, sitting in
                            Text("\(sitting.createdAt.formatted(date: .abbreviated, time: .shortened)) · Sitting \(index + 1)")
                                .font(.captionText.weight(.semibold)).foregroundStyle(Color.textSecondary)
                                .accessibilityAddTraits(.isHeader)
                            if tab == .transcript { transcript(sitting) } else { recording(sitting) }
                        }
                    }
                }.frame(maxWidth: 640, alignment: .leading).padding(Spacing.screenMargin)
                    .frame(maxWidth: .infinity)
            }
            .task(id: sourceVisible) {
                guard sourceVisible, let id = route.sourceMessageId else { return }
                await Task.yield()
                proxy.scrollTo(id, anchor: .center)
            }
        }
        .background(Color.appBackground.ignoresSafeArea())
        .foregroundStyle(Color.textPrimary)
        .tint(Color.accentText)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let section = viewModel.script?.section(route.sectionKey) {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(interview.progress(for: route.sectionKey) == .done ? "Record this part again" : "Resume this part") {
                            requestedSection = section
                        }
                    } label: { Image(systemName: "ellipsis") }.accessibilityLabel("Part options")
                }
            }
        }
        .modifier(InterviewCallLauncher(section: $requestedSection, interview: interview, services: services) { _ in tab = .transcript })
    }

    @ViewBuilder private var passage: some View {
        if let passage = viewModel.passage(interviewId: route.interviewId, sectionKey: route.sectionKey) {
            Text(passage.updatedAt.formatted(date: .abbreviated, time: .omitted))
                .font(.captionText).foregroundStyle(Color.textSecondary)
            if passage.title != sectionTitle(viewModel, interviewId: route.interviewId, key: route.sectionKey) {
                Text(passage.title).font(.journalDetailTitle).accessibilityAddTraits(.isHeader)
            }
            ForEach(Array(passage.paragraphs.enumerated()), id: \.offset) { _, text in storyParagraph(text) }
            Button("Read in my life story", systemImage: "book", action: showStory)
                .font(.captionText.weight(.semibold)).frame(minHeight: 44)
        } else if viewModel.isLoadingPassages {
            ProgressView("Loading passage").frame(maxWidth: .infinity)
        } else {
            Text(interview.progress(for: route.sectionKey) == .done
                 ? "There is no passage available for this part. You can still open the transcript or recording."
                 : "Your passage will appear here after you finish this part.")
                .font(.journalBody).foregroundStyle(Color.textSecondary)
        }
    }

    @ViewBuilder private func transcript(_ sitting: Chat) -> some View {
        if let messages = viewModel.messages(for: sitting.id) {
            if messages.isEmpty {
                if let text = sitting.rawTranscript, !text.isEmpty { storyParagraph(text) }
                else { Text("No transcript available.").font(.captionText).foregroundStyle(Color.textSecondary) }
            }
            ForEach(messages) { message in
                let user = message.role == .user
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(user ? "You" : "Argo").font(.captionText.weight(.semibold)).foregroundStyle(Color.textSecondary)
                    Text(message.text).font(.uiBody).textSelection(.enabled)
                }.padding(Spacing.m)
                    .background(user ? Color.accentTint : Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.large))
                    .overlay(RoundedRectangle(cornerRadius: CornerRadius.large).strokeBorder(Color.line, lineWidth: 1))
                    .padding(user ? .leading : .trailing, Spacing.l)
                    .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
                    .id(message.id)
            }
        } else { ProgressView("Loading transcript").frame(maxWidth: .infinity) }
    }

    @ViewBuilder private func recording(_ sitting: Chat) -> some View {
        if let path = sitting.recordingPath, !path.isEmpty {
            LifeSittingPlayer(sitting: sitting, path: path, media: services.media, playingSitting: $playingSitting)
                .id(path)
        } else {
            Label("Recording unavailable", systemImage: "waveform.slash")
                .font(.captionText).foregroundStyle(Color.textSecondary)
        }
    }
}

/// Uses the same audio controller and decrypted media URL as the voice-call player.
private struct LifeSittingPlayer: View {
    let sitting: Chat
    let path: String
    let media: MediaUploader
    @Binding var playingSitting: String?
    @StateObject private var audio = AudioPlayerController()
    @State private var levels: [CGFloat] = []
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: Spacing.s) {
            if audio.loadState == .unavailable {
                Label("Recording unavailable", systemImage: "waveform.slash").font(.captionText)
                Button("Retry recording") { attempt += 1 }
            } else {
                if audio.loadState == .loading { ProgressView("Loading recording").frame(maxWidth: .infinity) }
                if !levels.isEmpty {
                    WaveformView(levels: levels, color: Color.accentText)
                        .frame(height: 48)
                }
                Slider(value: Binding(get: { audio.currentTime }, set: { audio.setScrubTime($0) }),
                       in: 0...max(0.01, audio.duration), onEditingChanged: audio.scrubbing)
                    .accessibilityLabel("Recording position").tint(Color.accentWarm)
                HStack {
                    Text(time(audio.currentTime))
                    Spacer()
                    Text(time(audio.duration))
                }.font(.captionText.monospacedDigit()).foregroundStyle(Color.textSecondary)
                HStack(spacing: Spacing.l) {
                    skipButton(-15)
                    Button {
                        playingSitting = sitting.id
                        audio.togglePlayPause()
                    } label: {
                        Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                            .foregroundStyle(Color.onAccent).frame(width: 48, height: 48)
                            .background(Color.accentWarm, in: Circle())
                    }.accessibilityLabel(audio.isPlaying ? "Pause" : "Play")
                    skipButton(15)
                }.argoPlainButton().disabled(audio.loadState != .ready)
            }
        }.frame(maxWidth: .infinity).padding(Spacing.m).modifier(StoryCard())
        .task(id: attempt) {
            levels = []
            do {
                let url = try await media.localFileURL(for: path)
                try Task.checkCancellation()
                audio.load(url: url, fallbackDuration: sitting.recordingDurationSeconds)
                levels = await Self.envelope(url)
            } catch {
                if !Task.isCancelled { audio.load(url: nil, fallbackDuration: nil) }
            }
        }
        .onChange(of: playingSitting) { _, current in
            if current != sitting.id, audio.isPlaying { audio.togglePlayPause() }
        }
        .onDisappear { audio.teardown() }
    }

    private func skipButton(_ offset: Double) -> some View {
        Button {
            audio.setScrubTime(min(audio.duration, max(0, audio.currentTime + offset)))
        } label: {
            Image(systemName: offset < 0 ? "gobackward.15" : "goforward.15").frame(width: 44, height: 44)
        }.accessibilityLabel(offset < 0 ? "Back 15 seconds" : "Forward 15 seconds")
    }

    private func time(_ value: Double) -> String {
        let seconds = Int(max(0, value))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// Sample a bounded window per bar, including for hour-long recordings.
    nonisolated private static func envelope(_ url: URL) async -> [CGFloat] {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false),
              file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024) else { return [] }
        var peaks: [Float] = []
        for index in 0..<50 {
            if Task.isCancelled { return [] }
            file.framePosition = file.length * Int64(index) / 50
            let count = AVAudioFrameCount(min(1024, file.length - file.framePosition))
            guard (try? file.read(into: buffer, frameCount: count)) != nil,
                  let samples = buffer.floatChannelData?[0] else { return [] }
            let window = UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))
            peaks.append(window.reduce(0) { max($0, abs($1)) })
        }
        let peak = max(0.001, peaks.max() ?? 0)
        return peaks.map { CGFloat($0 / peak) }
    }
}

#if DEBUG
/// The existing life-story screenshot route accepts -shot-tab interviews, parts,
/// passage, transcript, recording or completed. Only completed seeds all seven parts.
struct LifeStoryScreenshot: View {
    let services: AppServices
    @StateObject private var model: LifeStoryViewModel
    private let screen: String
    private static let interviewId = "sample-life-interview"

    /// Three seconds of synthetic tone for the recording controls in screenshot mode.
    private static let sampleAudioPath: String? = {
        let path = "DemoMedia/life-story-sample.caf"
        let url = URL.documentsDirectory.appendingPathComponent(path)
        if FileManager.default.fileExists(atPath: url.path) { return path }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000),
              let samples = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            let t = Double(i) / 8_000
            samples[i] = Float(sin(t * 2 * .pi * 220) * abs(sin(t * .pi * 3)) * 0.08)
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            return path
        } catch { return nil }
    }()

    init(services: AppServices) {
        self.services = services
        let arguments = CommandLine.arguments
        screen = arguments.firstIndex(of: "-shot-tab").flatMap {
            arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil
        } ?? "story"
        let date = Date(timeIntervalSince1970: 1_790_780_400)
        let chat = Chat(id: "sample-life-sitting", userId: MockData.userId, kind: .voice,
                        title: "Life story: Life chapters", createdAt: date, lastMessageAt: date.addingTimeInterval(180),
                        recordingPath: Self.sampleAudioPath, recordingDurationSeconds: 3,
                        interviewId: Self.interviewId, interviewSection: "A", interviewItem: "A1", interviewSectionDone: true)
        let turns = [
            ChatMessage(role: .assistant, text: "What do you remember about the bus ride?", createdAt: date),
            ChatMessage(role: .user, text: "My father taught me the bus route before he let me take it alone. He waited for me to spot the green shutters on the corner.", createdAt: date.addingTimeInterval(25)),
            ChatMessage(role: .assistant, text: "What happened when you took that route again?", createdAt: date.addingTimeInterval(65)),
            ChatMessage(role: .user, text: "Years later I took my daughter on the same bus. The shutters were gone, but I still knew when to ring the bell.", createdAt: date.addingTimeInterval(85))
        ]
        let titles = ["Life chapters", "Key scenes: the bright ones", "Key scenes: the hard and the deep",
                      "What comes next", "Challenges", "What you believe", "The theme"]
        let sections = zip(["A", "B", "C", "D", "E", "F", "G"], titles).map { key, title in
            LifeInterviewSection(key: key, title: title, minutes: 15, sensitive: key == "C",
                                 opening: "Tell me about this part of your life.",
                                 items: [LifeInterviewItem(key: key + "1", title: title, question: "What stands out?")])
        }
        var chats = [chat]
        var messages = [chat.id: turns]
        if screen == "completed" {
            for (index, section) in sections.dropFirst().enumerated() {
                let id = "sample-life-\(section.key)"
                let time = date.addingTimeInterval(Double(index + 1) * 240)
                chats.append(Chat(id: id, userId: MockData.userId, kind: .voice,
                                  title: "Life story: " + section.title, createdAt: time, lastMessageAt: time,
                                  interviewId: Self.interviewId, interviewSection: section.key,
                                  interviewItem: section.items.first?.key, interviewSectionDone: true))
                messages[id] = [ChatMessage(role: .user, text: "Skip", createdAt: time)]
            }
        }
        _model = StateObject(wrappedValue: LifeStoryViewModel(
            chats: MockChatRepository(chats: chats, messages: messages),
            completedWriter: { _, _ in
                LifeStoryEdition.Section(title: "Finding my way home", paragraphs: [
                    "My father taught me to find our stop by the green shutters on the corner. He let me notice them myself before I rang the bell.",
                    "Years later, with my daughter beside me on the same bus, I knew our stop even though the shutters were gone."
                ])
            },
            loadScript: { LifeInterviewScript(version: "sample", sections: sections) }
        ))
    }

    var body: some View {
        Group {
            if screen == "parts" {
                LifeInterviewDetailView(viewModel: model, services: services, interviewId: Self.interviewId, showStory: {})
            } else if let tab = PartTab.allCases.first(where: { $0.rawValue.lowercased() == screen }) {
                LifePartView(viewModel: model, services: services,
                             route: PartRoute(interviewId: Self.interviewId, sectionKey: "A", initialTab: tab), showStory: {})
            } else {
                LifeStoryView(services: services, screenshotModel: model, tab: screen == "interviews" ? .interviews : .story)
            }
        }
        .task { await model.start() }
    }
}
#endif
