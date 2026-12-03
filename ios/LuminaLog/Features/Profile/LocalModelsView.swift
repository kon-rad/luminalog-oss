import SwiftUI

struct LocalModelsView: View {
    let manager: LocalModelManager
    @State private var errorMessage: String?
    @State private var removing: LocalModelDescriptor?

    var body: some View {
        List {
            Section {
                if case .local(let id) = manager.selection, !manager.models.contains(where: { $0.id == id }) {
                    Label("Selected model unavailable in this version", systemImage: "exclamationmark.triangle")
                }
                Button {
                    select(.hosted)
                } label: {
                    HStack {
                        Text("Hosted AI")
                        Spacer()
                        if manager.selection == .hosted { Image(systemName: "checkmark") }
                    }
                }
            } header: {
                Text("New text and voice conversations")
            } footer: {
                Text("Each conversation keeps its original model. Life Story Interviews require Hosted AI. Other journal AI features use your provider settings.")
            }

            ForEach(manager.models) { model in
                Section {
                    Text(model.title).font(.headline)
                    Text("\(size(model.downloadBytes)) download · \(size(model.requiredFreeBytes)) free space needed")
                        .font(.caption)
                    recommendation(for: model)
                    controls(for: model)
                }
            }

            Section {
                Text("Local models generate replies and read available journal context on this iPhone. Your encrypted entries and conversations still sync. Update your other Argo apps before using local conversations across devices.")
            }
            .font(.footnote)
        }
        .navigationTitle("Local models")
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

    private func select(_ choice: LocalModelSelection) {
        do { try manager.select(choice) }
        catch { errorMessage = error.localizedDescription }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    @ViewBuilder private func recommendation(for model: LocalModelDescriptor) -> some View {
        let text = manager.eligibility(for: model.id, workload: .text)
        let voice = manager.eligibility(for: model.id, workload: .voice)
        if let issue = text.inferenceIssue {
            Text(issue.localizedDescription).font(.footnote)
        } else {
            if manager.recommendedModel(for: .text)?.id == model.id {
                Label("Recommended for text", systemImage: "text.bubble").font(.footnote)
            }
            if let issue = voice.inferenceIssue {
                Text("Voice: " + issue.localizedDescription).font(.footnote)
            } else if manager.recommendedModel(for: .voice)?.id == model.id {
                Label("Recommended for voice", systemImage: "waveform").font(.footnote)
            }
        }
    }

    @ViewBuilder private func controls(for model: LocalModelDescriptor) -> some View {
        let eligibility = manager.eligibility(for: model.id, workload: .text)
        let selected = manager.selection == .local(modelID: model.id)
        if selected { Label("Selected for new conversations", systemImage: "checkmark") }
        switch manager.state(for: model.id) {
        case .installed:
            Text(eligibility.inferenceIssue == nil ? "Downloaded · Ready for text" : "Downloaded").font(.caption)
            if eligibility.inferenceIssue == nil, !selected {
                Button("Use for new conversations") { select(.local(modelID: model.id)) }
            }
            Button("Remove download", role: .destructive) { removing = model }
        case .downloading(let received, let total):
            ProgressView(value: Double(received), total: Double(max(1, total))) {
                Text("Preparing model")
            } currentValueLabel: { Text(size(received) + " / " + size(total)) }
            Button("Cancel download") { manager.cancelDownload(modelID: model.id) }
        case .cancelling: ProgressView("Cancelling download")
        case .removing: ProgressView("Removing model")
        case .notInstalled, .failed, .cancelled:
            let state = manager.state(for: model.id)
            if case .failed(let issue) = state { Text(issue.localizedDescription).font(.footnote) }
            if case .cancelled = state { Text("Download cancelled").font(.footnote) }
            if let issue = eligibility.downloadIssue { Text(issue.localizedDescription).font(.footnote) }
            Button(state == .notInstalled ? "Download model" : "Retry download") {
                if manager.download(modelID: model.id) == nil {
                    errorMessage = "Wait for the current model operation to finish."
                }
            }
            .disabled(eligibility.downloadIssue != nil || eligibility.inferenceIssue != nil)
        }
    }
}

struct LocalModelsSheet: View {
    let manager: LocalModelManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LocalModelsView(manager: manager)
                .toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct ConversationModelLabel: View {
    let chat: Chat
    let models: LocalModelManager
    let sync: LocalChatSyncStatus
    @State private var showingModels = false

    var body: some View {
        VStack(spacing: 3) {
            if let id = chat.localModelID {
                let model = models.models.first { $0.id == id }
                Label("On device · " + (model?.title ?? "Unavailable model"), systemImage: "iphone")
                if model == nil || models.state(for: id) != .installed ||
                    models.eligibility(for: id, workload: chat.kind == .voice ? .voice : .text).inferenceIssue != nil {
                    Button("Manage local models") { showingModels = true }
                }
                if let issue = sync.issue(accountID: chat.userId, chatID: chat.id) { Text(issue) }
            } else {
                Label("Hosted AI", systemImage: "cloud")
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
