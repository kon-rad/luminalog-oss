import SwiftUI
import UIKit

struct VoiceCallDetailView: View {
    @StateObject private var viewModel: VoiceCallDetailViewModel
    @StateObject private var audio = AudioPlayerController()
    @State private var selectedTab: DetailTab = Self.initialTab
    @State private var isConfirmingDelete = false
    @State private var showingModelDetails = false

    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss

    enum DetailTab: String, CaseIterable {
        case home = "Home"
        case transcript = "Transcript"
        case messages = "Messages"
        case details = "Details"
    }

    private static var initialTab: DetailTab {
        #if DEBUG
        // Screenshot pipeline: `-shot-tab messages|transcript`.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "-shot-tab"), i + 1 < args.count,
           let tab = DetailTab.allCases.first(where: { $0.rawValue.lowercased() == args[i + 1] }) {
            return tab
        }
        #endif
        return .home
    }

    init(
        chatId: String,
        repository: ChatRepository,
        media: MediaUploader?,
        importer: VoiceRecordingImporter?
    ) {
        _viewModel = StateObject(wrappedValue: VoiceCallDetailViewModel(chatId: chatId, repository: repository, media: media, importer: importer))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let chat = viewModel.chat {
                ConversationModelLabel(chat: chat, models: services.localModels, sync: services.localChatSync, messages: viewModel.messages)
            }
            if let persona = viewModel.chat?.persona { PersonaHistoryLink(persona: persona) }
            ThemedPillSegmented(options: DetailTab.allCases, selection: $selectedTab,
                                title: { $0.rawValue }, accessibilityLabel: "Tab", minimumSegmentHeight: 44)
                .padding(.horizontal, Spacing.screenMargin)
                .padding(.vertical, Spacing.s)

            Rectangle().fill(Color.line).frame(height: 1)

            switch selectedTab {
            case .home:
                homeTab
            case .transcript:
                transcriptTab
            case .messages:
                messagesTab
            case .details:
                ConversationPromptDetailsView(messages: viewModel.messages)
            }
        }
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle(viewModel.chat?.title.isEmpty == false ? viewModel.chat!.title : "Voice call")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showingModelDetails = true } label: {
                        Label("Models used", systemImage: "cpu")
                    }
                    Divider()
                    Button {
                        UIPasteboard.general.string = transcriptText
                    } label: {
                        Label("Copy transcript", systemImage: "doc.on.doc")
                    }
                    .disabled(viewModel.messages.isEmpty)

                    Button(role: .destructive) {
                        isConfirmingDelete = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(Color.accentWarm)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Call options")
            }
        }
        .sheet(isPresented: $showingModelDetails) {
            ConversationModelDetailsView(details: ConversationModelDetails(chat: viewModel.chat, messages: viewModel.messages))
        }
        .confirmationDialog(
            "Delete this call?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task {
                    await viewModel.deleteChat()
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The recording, transcript, and all messages will be permanently removed.")
        }
        .task { await viewModel.start() }
        .onChange(of: viewModel.recordingURL) { _, url in
            audio.load(url: url, fallbackDuration: viewModel.chat?.recordingDurationSeconds)
        }
        .onDisappear { audio.teardown() }
    }

    // MARK: - Home tab

    private var homeTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.m) {
                playerCard
                metadataGrid
            }
            .padding(Spacing.m)
        }
    }

    @ViewBuilder private var playerCard: some View {
        switch viewModel.recordingState {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(Spacing.l)
        case .unavailable:
            HStack(spacing: Spacing.s) {
                Image(systemName: "waveform.slash")
                    .foregroundStyle(Color.textSecondary)
                Text("Recording not available")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(Spacing.m)
            .background(Color.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous))
        case .processing:
            HStack(spacing: Spacing.s) {
                ProgressView()
                Text("Processing recording…")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(Spacing.m)
            .background(Color.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous))
        case .ready:
            VStack(spacing: Spacing.s) {
                HStack(spacing: Spacing.m) {
                    Button {
                        audio.togglePlayPause()
                    } label: {
                        Image(systemName: audio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(Color.accentWarm)
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 4) {
                        Slider(
                            value: Binding(
                                get: { audio.currentTime },
                                set: { audio.setScrubTime($0) }
                            ),
                            in: 0...max(audio.duration, 0.1),
                            onEditingChanged: { audio.scrubbing($0) }
                        )
                        .tint(Color.accentWarm)

                        HStack {
                            Text(formatTime(audio.currentTime))
                            Spacer()
                            Text(formatTime(audio.duration))
                        }
                        .font(.captionText.monospacedDigit())
                        .foregroundStyle(Color.textSecondary)
                    }

                    if let url = viewModel.recordingURL {
                        ShareLink(item: url) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 28))
                                .foregroundStyle(Color.accentWarm)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(Spacing.m)
            .background(Color.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous))
        }
    }

    private var metadataGrid: some View {
        let date = viewModel.chat?.createdAt
        return LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: Spacing.m) {
            MetadataTile(label: "Words", value: "\(viewModel.wordCount)")
            MetadataTile(label: "Duration", value: formatDuration(resolvedDuration))
            MetadataTile(
                label: "Date",
                value: date.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "-"
            )
            MetadataTile(label: "Messages", value: "\(viewModel.messages.count)")
        }
    }

    private var resolvedDuration: Double? {
        if let s = viewModel.chat?.recordingDurationSeconds, s > 0 { return s }
        if audio.duration > 0 { return audio.duration }
        if let first = viewModel.messages.first?.createdAt,
           let last = viewModel.messages.last?.createdAt {
            let span = last.timeIntervalSince(first)
            if span > 0 { return span }
        }
        return nil
    }

    // MARK: - Transcript tab

    @ViewBuilder private var transcriptTab: some View {
        if viewModel.messages.isEmpty {
            EmptyStateView(
                systemImage: "text.bubble",
                title: "No transcript",
                message: "The transcript will appear here after the call is processed."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    ForEach(viewModel.messages) { message in
                        TranscriptMessageRow(message: message)
                    }
                }
                .padding(Spacing.s)
            }
        }
    }

    // MARK: - Messages tab

    private var messagesTab: some View {
        ScrollView {
            VStack(spacing: Spacing.s) {
                ForEach(viewModel.messages) { message in
                    MessageBubble(text: message.text, role: message.role, compact: true)
                    if let sources = message.sources, !sources.isEmpty {
                        SourcesDisclosure(sources: sources)
                    }
                }
            }
            .padding(Spacing.s)
        }
    }

    // MARK: - Helpers

    private var transcriptText: String {
        viewModel.messages.map { message in
            "\(message.role == .user ? "You" : "Argo"): \(message.text)"
        }.joined(separator: "\n\n")
    }

    private func formatTime(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func formatDuration(_ seconds: Double?) -> String {
        guard let s = seconds, s > 0 else { return "-" }
        return formatTime(s)
    }
}

// MARK: - Metadata tile

private struct MetadataTile: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(label)
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
            Text(value)
                .font(.uiBody.weight(.semibold))
                .foregroundStyle(Color.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.m)
        .background(Color.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous))
    }
}

// MARK: - Transcript message row

private struct TranscriptMessageRow: View {
    let message: ChatMessage

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Text(message.role == .user ? "You" : "Argo")
                    .font(.captionText.weight(.semibold))
                    .foregroundStyle(message.role == .user ? Color.accentWarm : Color.textSecondary)
                Text(message.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
            Text(message.text)
                .font(.uiBody)
                .foregroundStyle(Color.textPrimary)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Spacing.xs)
    }
}

// MARK: - Sources disclosure

private struct SourcesDisclosure: View {
    let sources: [MessageSource]
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: Spacing.s) {
                ForEach(Array(sources.enumerated()), id: \.offset) { _, source in
                    NavigationLink(value: JournalDetailRoute(entryId: source.journalId)) {
                        SourceChunkRow(source: source)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, Spacing.xs)
        } label: {
            Text("Sources (\(sources.count))")
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
        }
        .padding(.leading, Spacing.m)
        .tint(Color.textSecondary)
    }
}

private struct SourceChunkRow: View {
    let source: MessageSource

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.title.isEmpty ? source.journalId : source.title)
                        .font(.captionText.weight(.semibold))
                        .foregroundStyle(Color.textPrimary)
                    if !source.date.isEmpty {
                        Text(source.date)
                            .font(.captionText)
                            .foregroundStyle(Color.textSecondary)
                    }
                }
                Spacer()
                if source.score > 0 {
                    Text(String(format: "%.0f%%", source.score * 100))
                        .font(.captionText)
                        .foregroundStyle(Color.textSecondary)
                }
                Image(systemName: "chevron.right")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
            }
            if !source.snippet.isEmpty {
                Text(source.snippet)
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(Spacing.s)
        .background(Color.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous))
    }
}


/// The same turn-by-turn inspection is available live and after reopening a chat.
struct ConversationPromptDetailsView: View {
    let messages: [ChatMessage]

    var body: some View {
        let replies = messages.filter { $0.role == .assistant }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Spacing.s) {
                if replies.isEmpty {
                    Text("Prompt details appear after a reply.")
                        .font(.uiBody)
                        .foregroundStyle(Color.textSecondary)
                }
                ForEach(Array(replies.enumerated()), id: \.element.id) { index, reply in
                    DisclosureGroup {
                        if let details = reply.promptDetails {
                            if let requested = details.requestedTextModelID {
                                LabeledContent("Requested model", value: requested)
                                LabeledContent("Provider reported", value: details.reportedTextModelID ?? "Unavailable")
                            } else if let model = details.textModelID {
                                LabeledContent("Reply model", value: model)
                            }
                            rawSection("System prompt", details.systemPrompt)
                            DisclosureGroup("Injected context") {
                                if details.context.isEmpty {
                                    Text("No context was injected.").font(.captionText)
                                }
                                ForEach(Array(details.context.enumerated()), id: \.offset) { _, section in
                                    rawSection(section.title, section.content)
                                }
                            }
                            DisclosureGroup("Messages sent") {
                                ForEach(Array(details.messages.enumerated()), id: \.offset) { index, item in
                                    rawSection("\(index + 1). \(item.role)", item.content)
                                }
                            }
                        } else {
                            Text(reply.promptDetailsExceededStorageLimit == true
                                ? "This prompt exceeded the storage limit for a saved message."
                                : "No prompt details were recorded for this reply.")
                                .font(.captionText)
                                .foregroundStyle(Color.textSecondary)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            Text("Reply \(index + 1)").font(.uiBody.weight(.semibold))
                            Text(verbatim: reply.text).lineLimit(1)
                                .font(.captionText).foregroundStyle(Color.textSecondary)
                        }
                        .frame(minHeight: 44, alignment: .leading)
                    }
                    .padding(Spacing.s)
                    .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
                }
            }
            .font(.uiBody)
            .foregroundStyle(Color.textPrimary)
            .tint(Color.accentText)
            .padding(Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("conversationPromptDetails")
    }

    private func rawSection(_ title: String, _ content: String) -> some View {
        DisclosureGroup {
            Text(verbatim: content)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(verbatim: title).frame(minHeight: 44)
        }
    }
}

/// Use the persisted route, never today's settings, to describe a conversation.
/// Older records do not contain hosted model or speech-engine provenance.
struct ConversationModelDetails: Equatable {
    let textModel: String
    let speechToText: String
    let textToSpeech: String
    let explanation: String

    init(chat: Chat?, messages: [ChatMessage] = [], liveSpeech: Bool = false, effectiveVoice: CallVoiceChoice? = nil) {
        guard let chat else {
            textModel = "Not available yet"
            speechToText = "Not available yet"
            textToSpeech = "Not available yet"
            explanation = "Conversation details are still loading."
            return
        }
        let recordedUsage = messages.compactMap(\.modelUsage)
        let replyModels = Set(recordedUsage.compactMap(\.textModelID)).sorted()
        if !replyModels.isEmpty {
            textModel = (chat.localModelID == nil ? replyModels : replyModels.map(Self.textModelName)).joined(separator: "\n")
        } else if let id = chat.localModelID {
            textModel = Self.textModelName(id)
        } else {
            textModel = "Provider · model not recorded"
        }
        if chat.kind == .text {
            speechToText = "Not used for text replies"
            textToSpeech = "Not used for text replies"
            explanation = chat.localModelID == nil
                ? "Hosted reply models come from saved messages. Keyboard dictation uses its own speech engine."
                : "The text model is pinned to this conversation. Optional keyboard dictation is separate from the chat reply model."
        } else if liveSpeech {
            speechToText = "Parakeet TDT 0.6B v3 · on device"
            if let voice = effectiveVoice {
                textToSpeech = voice.isNeural ? "Kokoro-82M · \(voice.title) (\(voice.rawValue))" : "Apple system speech · Device voice"
            } else {
                textToSpeech = "Waiting for the first spoken reply"
            }
            explanation = chat.localModelID == nil
                ? "Hosted calls save the reply model reported by the server and the voices used during playback."
                : "New local calls save actual reply and speech usage with their messages. The voice can change for later replies; only voices whose playback starts are recorded."
        } else {
            let recognition = Set(recordedUsage.compactMap(\.speechToTextModelID)).sorted()
            let playback = Set(recordedUsage.flatMap(\.textToSpeechVoiceIDs)).sorted()
            speechToText = recognition.isEmpty ? "Not recorded" : recognition.map(Self.recognitionName).joined(separator: "\n")
            textToSpeech = playback.isEmpty ? "Not recorded" : playback.map(Self.playbackName).joined(separator: "\n")
            if recognition.isEmpty && playback.isEmpty {
                explanation = "This record does not contain speech-engine or voice details. Current settings cannot identify the engines used for an earlier call."
            } else {
                explanation = "Speech details come from saved messages. Multiple voices include changes or fallback during the call. Messages without recorded usage remain unknown; current settings are not substituted."
            }
        }
    }

    private static func textModelName(_ id: String) -> String {
        let title = LocalModelCatalog.curated.models.first { $0.id == id }?.title
        return title.map { "\($0) · \(id)" } ?? id
    }

    private static func recognitionName(_ id: String) -> String {
        id == "parakeet-tdt-0.6b-v3" ? "Parakeet TDT 0.6B v3 · on device" : id
    }

    private static func playbackName(_ id: String) -> String {
        if id == "apple-system:device" { return "Apple system speech · Device voice" }
        let prefix = "kokoro-82m:"
        guard id.hasPrefix(prefix) else { return id }
        let voiceID = String(id.dropFirst(prefix.count))
        let title = CallVoiceChoice(rawValue: voiceID)?.title ?? voiceID
        return "Kokoro-82M · \(title) (\(voiceID))"
    }
}

struct ConversationModelDetailsView: View {
    let details: ConversationModelDetails
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection(header: "Models used") {
                    ThemedRow { modelRow("Text model", value: details.textModel, icon: "cpu") }
                    ThemedDivider()
                    ThemedRow { modelRow("Speech to text", value: details.speechToText, icon: "mic") }
                    ThemedDivider()
                    ThemedRow { modelRow("Text to speech", value: details.textToSpeech, icon: "speaker.wave.2") }
                }
                Text(details.explanation)
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Conversation models")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationCornerRadius(CornerRadius.xLarge)
        .presentationBackground(Color.appBackground)
    }

    private func modelRow(_ title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Label(title, systemImage: icon)
                .font(.captionText)
                .foregroundStyle(Color.textSecondary)
            Text(value)
                .font(.uiBody)
                .foregroundStyle(Color.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
