import SwiftUI

struct AIModelSettingsView: View {
    let auth: AuthService
    let manager: LocalModelManager
    @StateObject private var model: AIModelSettingsViewModel
    @State private var showingProviderChoices = false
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
                        Text("Applies to new text chats and voice calls. Existing chats keep their source and local model. Life Story Interviews require Provider.")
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
        .sheet(isPresented: $showingProviderChoices) {
            ModalChoiceSheet(title: "Provider", choices: AIProvider.allCases.map { ($0.title, $0.rawValue) },
                             selection: model.preference.provider.rawValue) { value in
                guard let provider = AIProvider(rawValue: value) else { return }
                model.preference.provider = provider
                model.destinationChanged()
            }
        }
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
                    Label("Provider · " + provider + " · " + (saved.modelID.isEmpty && saved.provider == .managed ? "Gemini 4 Neon" : saved.modelID.isEmpty ? "Provider default" : saved.modelID), systemImage: "cloud")
                        .font(.entryTitle).foregroundStyle(Color.textPrimary)
                    if saved.hasOverride, saved.voiceContextConsent != true {
                        Text("Text uses \(saved.conversationLabel). Confirm voice context sharing below to use this model in calls.")
                            .font(.captionText).foregroundStyle(Color.textSecondary)
                    } else {
                        Text(saved.modelID.isEmpty ? "Text and voice replies use the provider’s default conversation model."
                             : "Text and voice replies use \(saved.modelID).")
                            .font(.captionText).foregroundStyle(Color.textSecondary)
                    }
                } else {
                    Label("Provider · Settings unavailable", systemImage: "cloud")
                        .font(.entryTitle).foregroundStyle(Color.textPrimary)
                }
            }
        }
    }

    private var providerPanel: some View {
        VStack(alignment: .leading, spacing: Spacing.cardGap) {
            card("Conversation model") {
                Text("Use this provider for hosted text chats, spoken replies, journal analysis and prompts. Calls recognize and play speech on this device.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
                choiceButton("Provider", value: model.preference.provider.title) { showingProviderChoices = true }
                if model.preference.provider == .venice {
                    veniceModelPicker
                } else {
                    field("Model ID", text: $model.preference.modelID)
                    Text("OpenAI and custom providers require a model ID to save. Other providers can use their default. Load models to browse the catalog.")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                }
                if model.preference.provider == .custom {
                    field("HTTPS API base URL", text: Binding(get: { model.preference.baseURL }, set: {
                        model.preference.baseURL = $0
                        model.destinationChanged()
                    }))
                        .keyboardType(.URL)
                    Text("Use a public, OpenAI-compatible HTTPS endpoint. Changing the endpoint requires a key saved for that endpoint. Argo checks public-network access on the server.")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                }
            }

            card("Your data and consent", font: .captionText) {
                Text("Argo’s proxy sends your text AI context and any personal API key to the selected provider. Context can include call transcripts, journal text, chats, profile information and recalled memories.")
                Text("Privacy and retention vary by provider and model. Review their terms. An E2EE model name alone does not establish client-to-enclave encryption.")
                Text("Keys stay in this device’s Keychain for the signed-in account. Signing out stops their use.")
                if model.preference.hasOverride {
                    Toggle("Allow this provider to receive my text and voice conversation context", isOn: $model.preference.consent)
                        .frame(minHeight: 44)
                        .tint(Color.accentText)
                }
            }

            if model.preference.provider != .managed {
                card("Personal API key") {
                    Text(model.hasSavedKey ? "A key is saved for this account and provider endpoint." : "A personal API key is required. No saved key for this selection.")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                    SecureField("API key", text: $model.keyInput)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .modifier(InputStyle())
                        .accessibilityIdentifier("aiModels.apiKey")
                    AISettingsAction("Save key", enabled: !model.keyInput.isEmpty && model.preference.consent) { model.saveKey() }
                    AISettingsAction("Remove key", enabled: model.hasSavedKey, role: .destructive) { model.removeKey() }
                }
            }

            card("Provider settings") {
                AISettingsAction("Save provider settings") { model.save() }
                if manager.selection != .hosted {
                    AISettingsAction("Use Provider for new conversations", enabled: manager.accountID == model.accountID) {
                        model.activateProvider(using: manager)
                    }
                }
                AISettingsAction("Load models") { Task { await model.loadModels() } }
                if model.isLoading { ProgressView("Loading catalog") }
                Text("Catalog access checks the model list. A successful check does not verify inference. Argo keeps your chosen provider if a request fails.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
                if let message = model.message {
                    Text(message).font(.captionText).accessibilityIdentifier("aiModels.status")
                }
                if let error = model.errorMessage {
                    Text(error).font(.captionText).foregroundStyle(Color.danger)
                        .accessibilityIdentifier("aiModels.error")
                }
            }
            if model.preference.provider != .venice && !model.models.isEmpty {
                card("Available models") {
                    ForEach(model.models) { item in
                        Button {
                            model.preference.modelID = item.id
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.id).multilineTextAlignment(.leading)
                                    Spacer()
                                    if model.preference.modelID == item.id { Image(systemName: "checkmark") }
                                }
                                if let privacy = item.privacy {
                                    Text("Provider-reported privacy: \(privacy)")
                                        .font(.captionText).foregroundStyle(Color.textSecondary)
                                }
                            }
                            .frame(minHeight: 44)
                        }
                        .tint(Color.accentText)
                        .accessibilityAddTraits(model.preference.modelID == item.id ? .isSelected : [])
                    }
                    Text("Select a model, then save settings. Catalog metadata is reported by the provider.")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                }
            }
        }
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .modifier(InputStyle())
    }

    private var veniceModelPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            choiceButton("Model", value: model.veniceModels.first(where: { $0.id == model.preference.modelID })?.name
                         ?? (model.preference.modelID.isEmpty ? "Gemini 4 Neon (recommended)" : model.preference.modelID)) {
                showingModelChoices = true
            }
            .accessibilityIdentifier("aiModels.veniceModel")
            if !model.veniceCatalogDate.isEmpty {
                Text(model.hasLoadedModels
                     ? "Showing the models returned for your API key."
                     : "Models checked \(model.veniceCatalogDate). Your API key may have a different model list.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            if let selected = model.veniceModels.first(where: { $0.id == model.preference.modelID }),
               let privacy = selected.privacy {
                Text("Provider-reported privacy: \(privacy)")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            Text("Choose a model, then save settings. Load models to check your account’s current catalog.")
                .font(.captionText).foregroundStyle(Color.textSecondary)
        }
    }

    private var modelChoices: [(String, String)] {
        var choices = [("Gemini 4 Neon (recommended)", "")]
        if !model.preference.modelID.isEmpty && !model.veniceModels.contains(where: { $0.id == model.preference.modelID }) {
            choices.append((model.preference.modelID, model.preference.modelID))
        }
        choices += model.veniceModels.map { ($0.name, $0.id) }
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

    private struct InputStyle: ViewModifier {
        func body(content: Content) -> some View {
            content.textFieldStyle(.plain)
                .padding(.horizontal, Spacing.s)
                .frame(minHeight: 44)
                .background(Color.secondaryBackground, in: RoundedRectangle(cornerRadius: CornerRadius.small))
                .overlay(RoundedRectangle(cornerRadius: CornerRadius.small).strokeBorder(Color.line, lineWidth: 1))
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
