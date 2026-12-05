import Foundation

enum AISettingsPanel: String, CaseIterable {
    case local = "Local"
    case provider = "Argo Managed"
}

@MainActor
final class AIModelSettingsViewModel: ObservableObject {
    @Published private(set) var panel: AISettingsPanel
    @Published var preference = AIModelPreference()
    @Published var keyInput = ""
    @Published private(set) var hasSavedKey = false
    @Published private(set) var accountID: String?
    @Published private(set) var models: [AIModelsResponse.Model] = []
    @Published private(set) var hasLoadedModels = false
    @Published private(set) var isLoading = false
    @Published private(set) var message: String?
    @Published private(set) var errorMessage: String?

    private let store: AIModelSettingsStore?
    private let api: ProxyAPIClient?
    private let veniceCatalog: VeniceModelCatalog

    init(store: AIModelSettingsStore?, api: ProxyAPIClient?, veniceCatalog: VeniceModelCatalog = .bundled,
         initialPanel: AISettingsPanel = .provider) {
        self.panel = initialPanel
        self.store = store
        self.api = api
        self.veniceCatalog = veniceCatalog
    }

    var savedPreference: AIModelPreference? { try? store?.preference(for: accountID) }

    func browse(_ panel: AISettingsPanel) {
        if self.panel != panel { keyInput = "" }
        self.panel = panel
    }

    @discardableResult
    func activateProvider(using manager: LocalModelManager) -> Bool {
        guard let accountID, manager.accountID == accountID else {
            errorMessage = AIModelSettingsError.accountChanged.localizedDescription
            message = nil
            return false
        }
        guard keyInput.isEmpty else {
            errorMessage = "Save or clear the edited API key before using this provider."
            message = nil
            return false
        }
        guard save() else { return false }
        do {
            try manager.select(.hosted)
            message = "New conversations will use Argo Managed."
            return true
        } catch {
            errorMessage = error.localizedDescription
            message = nil
            return false
        }
    }

    var veniceCatalogDate: String { String(veniceCatalog.updatedAt.prefix(10)) }

    var veniceModels: [VeniceModelCatalog.Model] {
        guard preference.provider == .managed || preference.provider == .venice else { return [] }
        guard hasLoadedModels else { return preference.provider == .managed
            ? veniceCatalog.models.filter { $0.privacy == "anonymized" && !$0.name.localizedCaseInsensitiveContains("venice") }
            : veniceCatalog.models }
        // Authenticated discovery replaces the public snapshot, including an empty result.
        return models.filter { preference.provider != .managed || $0.privacy == "anonymized" }.map { item in
            let known = veniceCatalog.models.first { $0.id == item.id }
            return VeniceModelCatalog.Model(id: item.id, name: known?.name ?? item.id,
                                            privacy: item.privacy ?? known?.privacy)
        }.filter { preference.provider != .managed || !$0.name.localizedCaseInsensitiveContains("venice") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func load() {
        keyInput = ""
        models = []
        hasLoadedModels = false
        message = nil
        errorMessage = nil
        preference = .init()
        hasSavedKey = false
        accountID = store?.accountID
        do {
            guard let store else { throw AIModelSettingsError.signedOut }
            preference = try store.preference(for: accountID)
            if preference.provider != .managed && preference.hasOverride && preference.voiceContextConsent != true {
                preference.consent = false
                message = "To use this model in calls, confirm voice context sharing and save your provider settings."
            }
            try refreshKeyStatus()
        } catch { errorMessage = error.localizedDescription }
    }

    func destinationChanged() {
        keyInput = ""
        preference.consent = false
        models = []
        hasLoadedModels = false
        message = nil
        errorMessage = nil
        do { try refreshKeyStatus() }
        catch { hasSavedKey = false; errorMessage = error.localizedDescription }
    }

    private func refreshKeyStatus() throws {
        hasSavedKey = try store?.hasKey(provider: preference.provider, baseURL: preference.baseURL, account: accountID) ?? false
    }

    func saveKey() {
        do {
            guard let store else { throw AIModelSettingsError.signedOut }
            try preference.validate(requireModel: false)
            try store.saveKey(keyInput, provider: preference.provider, baseURL: preference.baseURL, account: accountID)
            keyInput = ""
            try refreshKeyStatus()
            errorMessage = nil
            message = "API key saved in this device's Keychain for this account."
        } catch { errorMessage = error.localizedDescription; message = nil }
    }

    func removeKey() {
        do {
            guard let store else { throw AIModelSettingsError.signedOut }
            try store.removeKey(provider: preference.provider, baseURL: preference.baseURL, account: accountID)
            keyInput = ""
            try refreshKeyStatus()
            errorMessage = nil
            message = "API key removed. Requests to this provider will fail until you save a key or select Argo managed."
        } catch { errorMessage = error.localizedDescription; message = nil }
    }

    @discardableResult
    func save() -> Bool {
        do {
            guard let store else { throw AIModelSettingsError.signedOut }
            try preference.validate()
            try refreshKeyStatus()
            guard preference.provider == .managed || hasSavedKey else { throw AIModelSettingsError.missingKey }
            try store.save(preference, for: accountID)
            errorMessage = nil
            message = "AI model settings saved for this account."
            return true
        } catch { errorMessage = error.localizedDescription; message = nil; return false }
    }

    func loadModels() async {
        guard !isLoading, let api else { return }
        let requestedAccount = accountID
        let requestedPreference = preference
        models = []
        hasLoadedModels = false
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await api.loadAIModels(preference: requestedPreference, accountID: requestedAccount)
            _ = try store?.requireAccount(requestedAccount)
            guard accountID == requestedAccount, preference == requestedPreference else { return }
            guard requestedPreference.provider == .managed || result.provider == requestedPreference.provider.rawValue else {
                throw AIModelSettingsError.providerMismatch
            }
            models = result.models.filter { !$0.id.isEmpty }
                .reduce(into: [AIModelsResponse.Model]()) { list, item in
                    if !list.contains(where: { $0.id == item.id }) { list.append(item) }
                }
                .sorted { $0.id < $1.id }
            hasLoadedModels = true
            message = "Model catalog accessible (\(result.provider)): \(models.count) models. This checks catalog access only, not inference or support for the selected model."
            errorMessage = nil
        } catch {
            guard accountID == requestedAccount else { return }
            message = nil
            // Do not surface upstream bodies which could echo a credential.
            errorMessage = error.localizedDescription
        }
    }
}
