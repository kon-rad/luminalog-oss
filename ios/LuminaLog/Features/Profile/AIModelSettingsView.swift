import SwiftUI

struct AIModelSettingsView: View {
    let auth: AuthService
    @StateObject private var model: AIModelSettingsViewModel

    init(auth: AuthService, api: ProxyAPIClient?) {
        self.auth = auth
        _model = StateObject(wrappedValue: AIModelSettingsViewModel(store: api?.modelSettings, api: api))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                card("Text AI") {
                    Text("Choose the provider for journal analysis, prompts and text chat. Embeddings, transcription and voice calls keep their existing settings.")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                    Picker("Provider", selection: Binding(get: { model.preference.provider }, set: {
                        model.preference.provider = $0
                        model.destinationChanged()
                    })) {
                        ForEach(AIProvider.allCases) { provider in
                            Text(provider.title).tag(provider)
                        }
                    }
                    .tint(Color.accentWarm)
                    if model.preference.provider == .venice {
                        veniceModelPicker
                    } else {
                        field("Model ID", text: $model.preference.modelID)
                        Text("OpenAI and custom providers require an exact model ID to save. You can leave it blank while loading the catalog. Other providers can use their default. Argo managed supports model overrides accepted by the server.")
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

                card("Your data and consent") {
                    Text("For text AI, Argo's proxy forwards your inference context to the selected provider. Context can include journal text, chat messages, profile information and recalled memories. Your personal API key passes through the proxy to authenticate with that provider.")
                    Text("Privacy and retention depend on the provider and the specific model, including Venice models. Review their terms. A model name containing E2EE does not establish client-to-enclave encryption.")
                    Text("Keys are stored only in this device's Keychain for your signed-in account. Settings are saved on this device per account. Signing out stops using that account's keys.")
                    if model.preference.hasOverride {
                        Toggle("I agree to send inference context to this provider for text AI", isOn: $model.preference.consent)
                            .tint(Color.accentWarm)
                    }
                }
                .font(.captionText)

                if model.preference.provider != .managed {
                    card("Personal API key") {
                        Text(model.hasSavedKey ? "A key is saved for this account and provider endpoint." : "A personal API key is required. No saved key for this selection.")
                            .font(.captionText).foregroundStyle(Color.textSecondary)
                        SecureField("API key", text: $model.keyInput)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("aiModels.apiKey")
                        HStack {
                            Button("Save key") { model.saveKey() }
                                .disabled(model.keyInput.isEmpty || !model.preference.consent)
                            Spacer()
                            Button("Remove key", role: .destructive) { model.removeKey() }
                                .disabled(!model.hasSavedKey)
                        }
                        .buttonStyle(.bordered)
                    }
                }

                card("Save and check catalog access") {
                    Button("Save settings") { model.save() }
                        .buttonStyle(.borderedProminent).tint(Color.accentWarm)
                    Button {
                        Task { await model.loadModels() }
                    } label: {
                        HStack {
                            if model.isLoading { ProgressView() }
                            Text("Load models")
                        }
                    }
                    .buttonStyle(.bordered)
                    Text("Checks GET /v1/ai/models. This does not run inference or verify that the selected model can generate text. Failures are shown here; Argo does not switch providers automatically.")
                        .font(.captionText).foregroundStyle(Color.textSecondary)
                    if let message = model.message {
                        Text(message).font(.captionText).accessibilityIdentifier("aiModels.status")
                    }
                    if let error = model.errorMessage {
                        Text(error).font(.captionText).foregroundStyle(.red)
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
                            .tint(Color.accentWarm)
                        }
                        Text("Select a model, then save settings. Catalog metadata is reported by the provider.")
                            .font(.captionText).foregroundStyle(Color.textSecondary)
                    }
                }
            }
            .padding(12)
            .disabled(model.accountID == nil || model.isLoading)
        }
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("AI models")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            model.load()
            for await _ in auth.authStateStream() { model.load() }
        }
        .onDisappear { model.keyInput = "" }
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .textFieldStyle(.roundedBorder)
    }

    private var veniceModelPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Model", selection: $model.preference.modelID) {
                Text("Venice default").tag("")
                if !model.preference.modelID.isEmpty,
                   !model.veniceModels.contains(where: { $0.id == model.preference.modelID }) {
                    Text("\(model.preference.modelID) (saved model, not listed)").tag(model.preference.modelID)
                }
                ForEach(model.veniceModels) { item in
                    Text("\(item.name) (\(item.id))").tag(item.id)
                }
            }
            .pickerStyle(.menu)
            .tint(Color.accentWarm)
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

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.sectionHeader).foregroundStyle(Color.textPrimary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 8))
    }
}
