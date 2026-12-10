import SwiftUI

struct AIModelSettingsView: View {
    let auth: AuthService
    let manager: LocalModelManager
    @StateObject private var model: AIModelSettingsViewModel
    @State private var showingModelChoices = false

    init(auth: AuthService, api: ProxyAPIClient?, manager: LocalModelManager,
         initialPanel: AISettingsPanel? = nil, store: AIModelSettingsStore? = nil) {
        self.auth = auth
        self.manager = manager
        _model = StateObject(wrappedValue: AIModelSettingsViewModel(
            store: store ?? api?.modelSettings, api: api,
            initialPanel: initialPanel ?? (manager.selection == .hosted ? .provider : .local)
        ))
    }

    var body: some View {
        ThemedScroll {
            ThemedSection(header: "Default for new conversations") {
                ThemedRow {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        activeDefault
                        Text("Applies to new text chats and voice calls. Existing chats keep their source and local model. Life Story Interviews use Argo Managed.")
                            .font(.captionText).foregroundStyle(Color.textSecondary)
                    }
                }
            }
            ThemedPillSegmented(options: AISettingsPanel.allCases,
                                selection: Binding(get: { model.panel }, set: model.browse),
                                title: { $0.rawValue }, accessibilityLabel: "AI configuration",
                                minimumSegmentHeight: 44)
            if model.panel == .local {
                LocalModelsPanel(manager: manager, auth: auth)
                    .disabled(manager.accountID == nil || manager.accountID != auth.currentUserId)
            } else {
                providerPanel.disabled(model.accountID == nil || model.isLoading)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.panel == .provider {
                HStack {
                    Spacer()
                    Button("Save") {
                        if model.save(), manager.selection != .hosted {
                            _ = model.activateProvider(using: manager)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.accountID == nil || !hasPendingProviderChange)
                    .accessibilityIdentifier("aiModels.save")
                }
                .padding(.horizontal, Spacing.screenMargin)
                .padding(.vertical, Spacing.s)
                // RootView's tab inset may not reach this nested NavigationStack.
                .padding(.bottom, AppTabBar.scrollBottomPadding)
                .background(Color.appBackground)
            }
        }
        .tint(Color.accentText)
        .navigationTitle("AI settings")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            model.load()
            for await account in auth.authStateStream() where model.accountID != account {
                model.load()
            }
        }
        .onDisappear { model.keyInput = "" }
        .sheet(isPresented: $showingModelChoices) {
            ModalChoiceSheet(title: "Model", choices: modelChoices,
                             selection: model.preference.modelID) { value in
                model.preference.modelID = value
            }
        }
    }

    @ViewBuilder private var activeDefault: some View {
        if manager.accountID == nil || manager.accountID != auth.currentUserId {
            Text("Account settings unavailable").font(.uiBody).foregroundStyle(Color.textSecondary)
        } else {
            switch manager.selection {
            case .local(let id):
                Label("Local · " + (manager.models.first { $0.id == id }?.title ?? "Unavailable model"),
                      systemImage: "iphone")
                    .font(.entryTitle).foregroundStyle(Color.textPrimary)
            case .hosted:
                if let saved = model.savedPreference {
                    let provider = saved.provider == .managed ? "Argo Managed" : saved.provider.title
                    Label(provider + " · " + (saved.modelID.isEmpty ? "DeepSeek V4.1 Flash Uncensored" : saved.modelID), systemImage: "cloud")
                        .font(.entryTitle).foregroundStyle(Color.textPrimary)
                    Text(saved.modelID.isEmpty ? "Text and voice replies use DeepSeek V4.1 Flash Uncensored."
                         : "Text and voice replies use \(saved.modelID).")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                } else {
                    Label("Argo Managed · Settings unavailable", systemImage: "cloud")
                        .font(.entryTitle).foregroundStyle(Color.textPrimary)
                }
            }
        }
    }

    private var providerPanel: some View {
        VStack(alignment: .leading, spacing: Spacing.cardGap) {
            card("Conversation model") {
                Text("Argo Managed")
                    .font(.entryTitle)
                Text("Choose an anonymized model for hosted text chats, spoken replies, journal analysis and prompts. Calls recognize and play speech on this device.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
                managedModelPicker
            }
            if let message = model.message {
                Text(message).font(.captionText).accessibilityIdentifier("aiModels.status")
            }
            if let error = model.errorMessage {
                Text(error).font(.captionText).foregroundStyle(Color.danger)
                    .accessibilityIdentifier("aiModels.error")
            }
        }
    }
    private var hasPendingProviderChange: Bool {
        model.preference != model.savedPreference || manager.selection != .hosted
    }

    private var managedModelPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            choiceButton("Model", value: model.veniceModels.first(where: { $0.id == model.preference.modelID })?.name
                         ?? (model.preference.modelID.isEmpty ? "DeepSeek V4.1 Flash Uncensored (recommended)" : model.preference.modelID)) {
                showingModelChoices = true
            }
            .accessibilityIdentifier("aiModels.managedModel")
            if !model.veniceCatalogDate.isEmpty {
                Text("Models checked \(model.veniceCatalogDate).")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            if let selected = model.veniceModels.first(where: { $0.id == model.preference.modelID }),
               let privacy = selected.privacy {
                Text("Model privacy: \(privacy)")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            Text("Choose a model, then tap Save.")
                .font(.captionText).foregroundStyle(Color.textSecondary)
        }
    }

    private var modelChoices: [(String, String)] {
        var choices = [("DeepSeek V4.1 Flash Uncensored (recommended)", "")]
        if !model.preference.modelID.isEmpty && !model.veniceModels.contains(where: { $0.id == model.preference.modelID }) {
            choices.append((model.preference.modelID, model.preference.modelID))
        }
        choices += model.veniceModels.filter { !["gemini-4-neon", "gemini-3-5-flash-lite"].contains($0.id) }.map { ($0.name, $0.id) }
        return choices
    }

    private func choiceButton(_ title: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Spacing.s) {
                Text(title).foregroundStyle(Color.textPrimary)
                Spacer(minLength: Spacing.s)
                Text(value).multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down").font(.captionText).accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }

    private func card<Content: View>(_ title: String, font: Font = .uiBody, @ViewBuilder content: () -> Content) -> some View {
        ThemedSection(header: title) {
            ThemedRow {
                VStack(alignment: .leading, spacing: Spacing.s) { content() }
                    .font(font).foregroundStyle(Color.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

}

/// Reusable native choice sheet. A selection closes the sheet, as do the close button and swipe gesture.
struct ModalChoiceSheet: View {
    let title: String
    let choices: [(label: String, value: String)]
    let selection: String
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(choices.indices, id: \.self) { index in
                        let choice = choices[index]
                        Button {
                            onSelect(choice.value)
                            dismiss()
                        } label: {
                            HStack {
                                Text(choice.label).multilineTextAlignment(.leading)
                                Spacer()
                                if selection == choice.value { Image(systemName: "checkmark") }
                            }
                            .frame(minHeight: 50)
                            .padding(.horizontal, Spacing.screenMargin)
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// A full-width action row shared by the local and provider panels.
struct AISettingsAction: View {
    let title: String
    let enabled: Bool
    let role: ButtonRole?
    let perform: () -> Void

    init(_ title: String, enabled: Bool = true, role: ButtonRole? = nil,
         perform: @escaping () -> Void) {
        self.title = title
        self.enabled = enabled
        self.role = role
        self.perform = perform
    }

    var body: some View {
        Button(role: role, action: perform) {
            Text(title)
                .font(.uiBody)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? (role == .destructive ? Color.danger : Color.accentText) : Color.textTertiary)
        .disabled(!enabled)
    }
}
