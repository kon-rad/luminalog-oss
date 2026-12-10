import SwiftUI

struct LocalModelsPanel: View {
    let manager: LocalModelManager
    let auth: AuthService
    @State private var errorMessage: String?
    @State private var removing: LocalModelDescriptor?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.cardGap) {
            if case .local(let id) = manager.selection, !manager.models.contains(where: { $0.id == id }) {
                Label("The selected model is unavailable in this version.", systemImage: "exclamationmark.triangle")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            ForEach(manager.models) { model in
                ThemedSection {
                    ThemedRow {
                        VStack(alignment: .leading, spacing: Spacing.s) {
                            Text(model.title)
                                .font(.entryTitle).foregroundStyle(Color.textPrimary)
                            Text("Download size: \(size(model.downloadBytes))")
                                .font(.captionText).foregroundStyle(Color.textSecondary)
                            Text("Free storage required: \(size(model.requiredFreeBytes))")
                                .font(.captionText).foregroundStyle(Color.textSecondary)
                            recommendation(for: model)
                            controls(for: model)
                        }
                    }
                }
            }

            ThemedSection {
                ThemedRow {
                    Text("Local models generate replies and read available journal context on this iPhone. Your encrypted entries and conversations still sync. Update your other Argo apps before using local conversations across devices.")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                }
            }
        }
        .tint(Color.accentText)
        .task { await manager.refreshInstalled() }
        .alert("Local models", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) { Button("OK") {} } message: { Text(errorMessage ?? "") }
        .confirmationDialog("Remove this downloaded model?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { model in
            Button("Remove model", role: .destructive) {
                Task {
                    do { try await manager.remove(modelID: model.id) }
                    catch { errorMessage = error.localizedDescription }
                }
            }
        } message: { _ in
            Text("A running local reply will stop. Conversations using this model will need it downloaded again.")
        }
    }

    private func useModel(_ id: String) {
        guard let owner = auth.currentUserId, manager.accountID == owner else {
            errorMessage = AIModelSettingsError.accountChanged.localizedDescription
            return
        }
        do { try manager.select(.local(modelID: id)) }
        catch { errorMessage = error.localizedDescription }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }

    @ViewBuilder private func recommendation(for model: LocalModelDescriptor) -> some View {
        let text = manager.eligibility(for: model.id, workload: .text)
        let voice = manager.eligibility(for: model.id, workload: .voice)
        if let issue = text.inferenceIssue {
            if issue == .insufficientMemory {
                Text("Requires approximately \(size(model.minimumTextMemoryBytes)) device memory for text")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
                Text("This iPhone reports approximately \(size(manager.deviceMemoryBytes)) physical memory, so this model is unavailable for text.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            } else {
                Text(issue.localizedDescription).font(.captionText).foregroundStyle(Color.textSecondary)
            }
        } else {
            if manager.recommendedModel(for: .text)?.id == model.id {
                Label("Recommended for text", systemImage: "text.bubble").font(.captionText).foregroundStyle(Color.textSecondary)
            }
            if let issue = voice.inferenceIssue {
                Text("Voice: " + issue.localizedDescription).font(.captionText).foregroundStyle(Color.textSecondary)
            } else if manager.recommendedModel(for: .voice)?.id == model.id {
                Label("Recommended for voice", systemImage: "waveform").font(.captionText).foregroundStyle(Color.textSecondary)
            }
        }
    }

    @ViewBuilder private func controls(for model: LocalModelDescriptor) -> some View {
        let eligibility = manager.eligibility(for: model.id, workload: .text)
        let selected = manager.selection == .local(modelID: model.id)
        if selected {
            Label("Selected for new conversations", systemImage: "checkmark")
                .font(.captionText).foregroundStyle(Color.accentText)
                .accessibilityAddTraits(.isSelected)
        }
        switch manager.state(for: model.id) {
        case .installed:
            Text(eligibility.inferenceIssue == nil ? "Downloaded · Ready for text" : "Downloaded").font(.captionText).foregroundStyle(Color.textSecondary)
            if eligibility.inferenceIssue == nil, !selected {
                AISettingsAction("Use for new conversations") { useModel(model.id) }
            }
            AISettingsAction("Remove download", role: .destructive) { removing = model }
        case .downloading(let received, let total):
            ProgressView(value: Double(received), total: Double(max(1, total))) {
                Text("Preparing model")
            } currentValueLabel: { Text(size(received) + " / " + size(total)) }
            AISettingsAction("Cancel download") { manager.cancelDownload(modelID: model.id) }
        case .cancelling: ProgressView("Cancelling download")
        case .removing: ProgressView("Removing model")
        case .notInstalled, .failed, .cancelled:
            let state = manager.state(for: model.id)
            if case .failed(let issue) = state { Text(issue.localizedDescription).font(.captionText).foregroundStyle(Color.danger) }
            if case .cancelled = state { Text("Download cancelled").font(.captionText).foregroundStyle(Color.textSecondary) }
            if let issue = eligibility.downloadIssue { Text(issue.localizedDescription).font(.captionText).foregroundStyle(Color.textSecondary) }
            AISettingsAction(state == .notInstalled ? "Download model" : "Retry download",
                        enabled: eligibility.downloadIssue == nil && eligibility.inferenceIssue == nil) {
                if manager.download(modelID: model.id) == nil {
                    errorMessage = "Wait for the current model operation to finish."
                }
            }
        }
    }
}

struct LocalModelsSheet: View {
    @EnvironmentObject private var services: AppServices
    let manager: LocalModelManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ThemedScroll { LocalModelsPanel(manager: manager, auth: services.auth) }
                .navigationTitle("Local models")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { dismiss() } }
        }
        .tint(Color.accentText)
        .presentationCornerRadius(CornerRadius.xLarge)
        .presentationBackground(Color.appBackground)
    }
}

struct ConversationModelLabel: View {
    let chat: Chat
    let models: LocalModelManager
    let sync: LocalChatSyncStatus
    var messages: [ChatMessage] = []
    var hostedPreference: AIModelPreference? = nil
    var showsManagementAction = true
    @State private var showingModels = false

    var body: some View {
        VStack(spacing: 3) {
            if let id = chat.localModelID {
                let model = models.models.first { $0.id == id }
                Label("On device · " + (model?.title ?? "Unavailable model"), systemImage: "iphone")
                if DevFlags.aiSettings && showsManagementAction && (model == nil || models.state(for: id) != .installed ||
                    models.eligibility(for: id, workload: chat.kind == .voice ? .voice : .text).inferenceIssue != nil) {
                    Button("Manage local models") { showingModels = true }
                }
                if let issue = sync.issue(accountID: chat.userId, chatID: chat.id) { Text(issue) }
            } else {
                if let reply = messages.last(where: { $0.role == .assistant }), let modelID = reply.modelUsage?.textModelID {
                    let requestOnly = reply.promptDetails?.requestedTextModelID != nil && reply.promptDetails?.reportedTextModelID == nil
                    Label((requestOnly ? "Requested · " : "Last reply · ") + modelID, systemImage: "cloud")
                } else {
                    Label(hostedPreference?.conversationLabel ?? "Hosted AI", systemImage: "cloud")
                }
            }
        }
        .font(.caption)
        .padding(.vertical, 4)
        .sheet(isPresented: $showingModels) {
            LocalModelsSheet(manager: models)
        }
    }
}

struct LocalSyncSummary: View {
    let status: LocalChatSyncStatus
    let accountID: String
    @State private var errorMessage: String?

    var body: some View {
        let issues = status.issueCount(accountID: accountID)
        let pending = status.pendingCount(accountID: accountID)
        VStack(alignment: .leading) {
            if issues > 0 {
                Label("Encrypted sync issues: \(issues)", systemImage: "exclamationmark.triangle")
                    .font(.subheadline.bold())
                Text("Some changes could not be confirmed. Check your conversations. You may need to re-enter missing text.")
                Button("Dismiss sync issues") {
                    do { try status.acknowledgeIssues(accountID: accountID) }
                    catch { errorMessage = "The dismissal could not be saved." }
                }
            }
            if pending > 0 { Text("Encrypted changes waiting to sync: \(pending)") }
            if let errorMessage { Text(errorMessage) }
        }
        .font(.footnote)
        .padding(.horizontal)
    }
}
