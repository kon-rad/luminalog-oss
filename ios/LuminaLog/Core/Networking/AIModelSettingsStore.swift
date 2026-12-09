import Foundation
import CryptoKit

enum AIProvider: String, Codable, CaseIterable, Identifiable {
    case managed = "default"
    case venice, morpheus, together, openai, custom

    var id: String { rawValue }
    var title: String {
        switch self {
        case .managed: return "Argo Managed (recommended)"
        case .openai: return "OpenAI"
        default: return rawValue.capitalized
        }
    }
}

struct AIModelPreference: Codable, Equatable {
    var provider: AIProvider = .managed
    var modelID = ""
    var baseURL = ""
    var consent = false
    // Absent in settings saved when the consent screen explicitly excluded calls.
    var voiceContextConsent: Bool? = nil

    var conversationLabel: String {
        let title = provider == .managed ? "Argo managed" : provider.title
        return modelID.isEmpty ? title : "\(title) · \(modelID)"
    }

    var hasOverride: Bool { provider != .managed || !modelID.isEmpty }

    func validate(requireModel: Bool = true) throws {
        guard provider == .managed || !hasOverride || consent else { throw AIModelSettingsError.consentRequired }
        if requireModel, provider == .openai || provider == .custom,
           modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AIModelSettingsError.missingModel
        }
        guard modelID.utf8.count <= 256,
              modelID.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw AIModelSettingsError.invalidModel
        }
        if provider == .custom {
            guard baseURL.utf8.count <= 2048,
                  baseURL.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  let url = URLComponents(string: baseURL),
                  url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw AIModelSettingsError.invalidEndpoint
            }
        }
    }
}

enum AIModelSettingsError: LocalizedError {
    case signedOut, accountChanged, consentRequired, voiceConsentRequired, missingKey, missingModel, invalidKey, invalidModel, invalidEndpoint, keychain, providerMismatch

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to configure AI models."
        case .accountChanged: return "Your account changed. Reopen AI settings and try again."
        case .consentRequired: return "Confirm that the selected provider may receive your inference context."
        case .voiceConsentRequired: return "Open AI settings and save your provider with permission to use voice conversation context."
        case .missingKey: return "Save an API key for this provider before continuing."
        case .missingModel: return "Enter a model ID for OpenAI or a custom provider. You can load the catalog first."
        case .invalidKey: return "Enter an API key without spaces or control characters."
        case .invalidModel: return "Enter a model ID without control characters."
        case .invalidEndpoint: return "Enter an HTTPS endpoint without a username, password, query or fragment. The server also checks that it is public."
        case .keychain: return "The API key could not be saved or removed in Keychain. Try again."
        case .providerMismatch: return "The server returned a different provider. The connection was not accepted."
        }
    }
}

/// The account lookup is live, never a UID captured when the app launched.
/// Preferences contain no secrets. Provider keys are device-only Keychain items.
final class AIModelSettingsStore {
    private let defaults: UserDefaults
    private let secrets: SecretStore
    private let currentUserID: () -> String?
    private let managedOnly: Bool

    init(defaults: UserDefaults = .standard, secrets: SecretStore = KeychainStore(),
         managedOnly: Bool = true, currentUserID: @escaping () -> String?) {
        self.defaults = defaults
        self.secrets = secrets
        self.currentUserID = currentUserID
        self.managedOnly = managedOnly
    }

    var accountID: String? { currentUserID().flatMap { $0.isEmpty ? nil : $0 } }

    func requireAccount(_ expected: String?) throws -> String {
        guard accountID == expected else { throw AIModelSettingsError.accountChanged }
        guard let expected else { throw AIModelSettingsError.signedOut }
        return expected
    }

    private func preferenceKey(_ account: String) -> String {
        "ai-models." + Data(account.utf8).base64EncodedString()
    }

    private func secretKey(_ account: String, _ provider: AIProvider, baseURL: String) -> String {
        var name = preferenceKey(account) + ".key." + provider.rawValue
        if provider == .custom {
            name += "." + SHA256.hash(data: Data(Self.endpointIdentity(baseURL).utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        return name
    }

    static func endpointIdentity(_ value: String) -> String {
        guard var url = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return value }
        url.scheme = url.scheme?.lowercased()
        url.host = url.host?.lowercased()
        if url.port == 443 { url.port = nil }
        while url.path.hasSuffix("/") { url.path.removeLast() }
        return url.string ?? value
    }

    func preference(for account: String?) throws -> AIModelPreference {
        let account = try requireAccount(account)
        guard let data = defaults.data(forKey: preferenceKey(account)) else { return .init() }
        // Corrupt preferences must not silently select managed inference.
        var value = try JSONDecoder().decode(AIModelPreference.self, from: data)
        // Personal-provider settings remain stored for a future BYOK UI, but are
        // never used while the managed-only experience is active.
        if managedOnly && value.provider != .managed {
            let selectedModel = value.modelID
            let preserveModel = value.provider == .venice && VeniceModelCatalog.bundled.models.contains {
                $0.id == selectedModel && $0.privacy == "anonymized" && !$0.name.localizedCaseInsensitiveContains("venice")
            }
            value.provider = .managed
            value.modelID = preserveModel ? selectedModel : ""
            value.baseURL = ""
        }
        if managedOnly && ["gemini-4-neon", "gemini-3-5-flash-lite"].contains(value.modelID) { value.modelID = "gemini-3-5-flash" }
        if managedOnly && !value.modelID.isEmpty && !VeniceModelCatalog.bundled.models.contains(where: {
            $0.id == value.modelID && $0.privacy == "anonymized" && !$0.name.localizedCaseInsensitiveContains("venice")
        }) { value.modelID = "" }
        if managedOnly && value.hasOverride { value.voiceContextConsent = true }
        return value
    }

    func save(_ preference: AIModelPreference, for account: String?) throws {
        let account = try requireAccount(account)
        var value = preference
        value.modelID = value.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        value.baseURL = value.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        try value.validate()
        value.voiceContextConsent = value.hasOverride ? (value.provider == .managed || value.consent) : nil
        defaults.set(try JSONEncoder().encode(value), forKey: preferenceKey(account))
    }

    func hasKey(provider: AIProvider, baseURL: String = "", account: String?) throws -> Bool {
        let account = try requireAccount(account)
        return secrets.data(for: secretKey(account, provider, baseURL: baseURL))?.isEmpty == false
    }

    func saveKey(_ key: String, provider: AIProvider, baseURL: String = "", account: String?) throws {
        let account = try requireAccount(account)
        guard !key.isEmpty, key.utf8.count <= 8192, key.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
            throw AIModelSettingsError.invalidKey
        }
        let data = Data(key.utf8)
        let name = secretKey(account, provider, baseURL: baseURL)
        secrets.set(data, for: name)
        guard secrets.data(for: name) == data else { throw AIModelSettingsError.keychain }
    }

    func removeKey(provider: AIProvider, baseURL: String = "", account: String?) throws {
        let account = try requireAccount(account)
        let name = secretKey(account, provider, baseURL: baseURL)
        secrets.remove(for: name)
        guard secrets.data(for: name) == nil else { throw AIModelSettingsError.keychain }
    }

    func headers(for account: String?, preference draft: AIModelPreference? = nil, catalogOnly: Bool = false, voiceTurn: Bool = false) throws -> [String: String] {
        // Signing out excludes every previous account's preferences and keys.
        guard account != nil else {
            guard accountID == nil else { throw AIModelSettingsError.accountChanged }
            return [:]
        }
        _ = try requireAccount(account)
        let preference = try draft ?? preference(for: account)
        try preference.validate(requireModel: !catalogOnly)
        guard preference.hasOverride else { return [:] }
        if voiceTurn, preference.voiceContextConsent != true { throw AIModelSettingsError.voiceConsentRequired }
        var headers: [String: String] = [:]
        if preference.provider != .managed { headers["X-Argo-AI-Provider"] = preference.provider.rawValue }
        if !preference.modelID.isEmpty { headers["X-Argo-AI-Model"] = preference.modelID }
        if preference.provider != .managed {
            let account = try requireAccount(account)
            guard let data = secrets.data(for: secretKey(account, preference.provider, baseURL: preference.baseURL)),
                  let key = String(data: data, encoding: .utf8), !key.isEmpty else {
                throw AIModelSettingsError.missingKey
            }
            headers["X-Argo-AI-Key"] = key
        }
        if preference.provider == .custom { headers["X-Argo-AI-Base-URL"] = preference.baseURL }
        return headers
    }
}

struct AIModelsResponse: Decodable {
    struct Model: Decodable, Identifiable {
        let id: String
        let privacy: String?
    }
    let models: [Model]
    let provider: String
}
