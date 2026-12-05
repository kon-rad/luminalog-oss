import XCTest
@testable import LuminaLog

private final class AISettingsSecrets: SecretStore {
    var values: [String: Data] = [:]
    var failWrites = false
    func data(for account: String) -> Data? { values[account] }
    func set(_ data: Data, for account: String) { if !failWrites { values[account] = data } }
    func remove(for account: String) { if !failWrites { values[account] = nil } }
}

private final class AISettingsIdentity { var uid: String? = "alice" }

private final class AISettingsToken: TokenProvider {
    var onToken: ((Bool) -> Void)?
    func idToken(forceRefresh: Bool) async throws -> String {
        onToken?(forceRefresh)
        return "token"
    }
}

private final class AISettingsURLProtocol: URLProtocol {
    static var requests: [URLRequest] = []
    static var handler: ((URLRequest) -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let (status, body) = Self.handler?(request) ?? (200, "{}")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class AIModelSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var secrets: AISettingsSecrets!
    private var identity: AISettingsIdentity!
    private var store: AIModelSettingsStore!

    override func setUp() {
        super.setUp()
        suite = "AIModelSettingsTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
        secrets = AISettingsSecrets()
        identity = AISettingsIdentity()
        let current = identity!
        store = AIModelSettingsStore(defaults: defaults, secrets: secrets, managedOnly: false, currentUserID: { current.uid })
        AISettingsURLProtocol.requests = []
        AISettingsURLProtocol.handler = nil
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        AISettingsURLProtocol.handler = nil
        super.tearDown()
    }

    private func preference(_ provider: AIProvider = .venice, model: String = "model-a",
                            base: String = "") -> AIModelPreference {
        AIModelPreference(provider: provider, modelID: model, baseURL: base, consent: true)
    }

    private func configure(_ provider: AIProvider = .venice, model: String = "model-a",
                           base: String = "") throws {
        try store.saveKey("personal-test-key", provider: provider, baseURL: base, account: "alice")
        try store.save(preference(provider, model: model, base: base), for: "alice")
    }

    private func client(token: AISettingsToken = AISettingsToken()) -> ProxyAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AISettingsURLProtocol.self]
        return ProxyAPIClient(baseURL: URL(string: "https://proxy.test/prefix")!, tokenProvider: token,
                              session: URLSession(configuration: config), modelSettings: store)
    }

    @MainActor
    func testBrowsingAndSavingProviderLeavesMissingLocalDefaultPinned() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.store.install(modelID: fixture.model.id)
        let manager = fixture.manager()
        await manager.setAccount("alice")
        let local = LocalModelSelection.local(modelID: fixture.model.id)
        try manager.select(local)
        try await manager.remove(modelID: fixture.model.id)

        let model = AIModelSettingsViewModel(store: store, api: client(), initialPanel: .local)
        model.load()
        model.browse(.provider)
        XCTAssertEqual(model.panel, .provider)
        model.preference = preference(.managed, model: "hosted-text")
        XCTAssertEqual(model.savedPreference, AIModelPreference())
        XCTAssertEqual(manager.selection, local)
        XCTAssertTrue(model.save())
        model.keyInput = "unsaved-test-key"
        model.browse(.local)
        XCTAssertTrue(model.keyInput.isEmpty)
        XCTAssertEqual(model.savedPreference?.modelID, "hosted-text")
        let restored = fixture.manager()
        await restored.setAccount("alice")
        XCTAssertEqual(restored.selection, local)
        XCTAssertThrowsError(try restored.requirePrepared(modelID: fixture.model.id, workload: .text))
    }

    @MainActor
    func testProviderActivationRequiresValidSavedSettingsForTheSameAccount() async throws {
        let fixture = try ModelFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.store.install(modelID: fixture.model.id)
        let manager = fixture.manager()
        await manager.setAccount("alice")
        let local = LocalModelSelection.local(modelID: fixture.model.id)
        try manager.select(local)

        let model = AIModelSettingsViewModel(store: store, api: client())
        model.load()
        model.preference = preference(.openai, model: "")
        model.preference.consent = false
        XCTAssertFalse(model.activateProvider(using: manager))
        XCTAssertEqual(model.errorMessage, AIModelSettingsError.consentRequired.localizedDescription)
        model.preference.consent = true
        XCTAssertFalse(model.activateProvider(using: manager))
        XCTAssertEqual(model.errorMessage, AIModelSettingsError.missingModel.localizedDescription)
        model.preference.modelID = "text-model"
        XCTAssertFalse(model.activateProvider(using: manager))
        XCTAssertEqual(model.errorMessage, AIModelSettingsError.missingKey.localizedDescription)
        XCTAssertEqual(manager.selection, local)
        XCTAssertEqual(model.savedPreference, AIModelPreference())

        model.keyInput = "test-provider-key"
        model.saveKey()
        model.keyInput = "edited-key"
        XCTAssertFalse(model.activateProvider(using: manager))
        model.keyInput = ""
        identity.uid = "bob"
        XCTAssertFalse(model.activateProvider(using: manager))
        XCTAssertEqual(manager.selection, local)
        model.load()
        XCTAssertFalse(model.activateProvider(using: manager))
        XCTAssertEqual(manager.selection, local)

        identity.uid = "alice"
        model.load()
        model.preference = preference(.openai, model: "text-model")
        XCTAssertTrue(model.activateProvider(using: manager))
        XCTAssertEqual(try store.headers(for: "alice")["X-Argo-AI-Model"], "text-model")
        XCTAssertEqual(manager.selection, .hosted)
        let restored = fixture.manager()
        await restored.setAccount("alice")
        XCTAssertEqual(restored.selection, .hosted)
    }

    func testManagedDefaultHasNoHeaders() throws {
        XCTAssertTrue(try store.headers(for: "alice").isEmpty)
    }

    func testManagedOnlyRoutingPreservesAnonymizedLegacyModelWithoutPersonalKey() throws {
        try configure(.venice, model: "gemini-4-neon")
        let current = identity!
        let active = AIModelSettingsStore(defaults: defaults, secrets: secrets,
                                          currentUserID: { current.uid })
        XCTAssertEqual(try active.preference(for: "alice").provider, .managed)
        XCTAssertEqual(try active.headers(for: "alice", voiceTurn: true),
                       ["X-Argo-AI-Model": "gemini-4-neon"])
        var managed = AIModelPreference()
        managed.modelID = "gemini-4-neon"
        XCTAssertNoThrow(try active.save(managed, for: "alice"))
        XCTAssertEqual(try active.headers(for: "alice", voiceTurn: true)["X-Argo-AI-Model"],
                       "gemini-4-neon")
    }

    func testManagedOnlyRoutingDropsAFormerNonAnonymizedModel() throws {
        try configure(.venice, model: "amazon-ergo-1-0")
        let current = identity!
        let active = AIModelSettingsStore(defaults: defaults, secrets: secrets,
                                          currentUserID: { current.uid })
        XCTAssertEqual(try active.preference(for: "alice").modelID, "")
        XCTAssertTrue(try active.headers(for: "alice", voiceTurn: true).isEmpty)
    }

    func testManagedModelOverrideOmitsProviderAndKey() throws {
        try store.save(preference(.managed), for: "alice")
        XCTAssertEqual(try store.headers(for: "alice"), ["X-Argo-AI-Model": "model-a"])
    }

    func testAccountSwitchAndSignOutExcludePreviousCredentialsAndPreferences() throws {
        try configure()
        XCTAssertEqual(try store.headers(for: "alice")["X-Argo-AI-Key"], "personal-test-key")
        identity.uid = "bob"
        XCTAssertThrowsError(try store.headers(for: "alice"))
        XCTAssertTrue(try store.headers(for: "bob").isEmpty)
        XCTAssertFalse(try store.hasKey(provider: .venice, account: "bob"))
        XCTAssertThrowsError(try store.saveKey("wrong-account", provider: .venice, account: "alice"))
        identity.uid = nil
        XCTAssertTrue(try store.headers(for: nil).isEmpty)
        XCTAssertThrowsError(try store.preference(for: "alice"))
        XCTAssertThrowsError(try store.save(.init(), for: nil))
        identity.uid = "alice"
        XCTAssertEqual(try store.headers(for: "alice")["X-Argo-AI-Key"], "personal-test-key")
    }

    func testCustomKeyBoundToNormalizedEndpoint() throws {
        try configure(.custom, base: "https://EXAMPLE.com:443/v1/")
        XCTAssertTrue(try store.hasKey(provider: .custom, baseURL: "https://example.com/v1", account: "alice"))
        for url in ["https://other.example/v1", "https://example.com/other", "https://example.com:8443/v1"] {
            try store.save(preference(.custom, base: url), for: "alice")
            XCTAssertThrowsError(try store.headers(for: "alice"))
        }
    }

    func testKeysNeverStoredInPreferencesAndProviderKeysAreSeparate() throws {
        try configure()
        let stored = defaults.persistentDomain(forName: suite)!
        for value in stored.values {
            if let data = value as? Data {
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("personal-test-key"))
            }
        }
        XCTAssertFalse(try store.hasKey(provider: .together, account: "alice"))
        try store.save(preference(.together), for: "alice")
        XCTAssertThrowsError(try store.headers(for: "alice"))
    }

    @MainActor
    func testUpgradingATextOnlySelectionRequiresVoiceConsentBeforeFirstVoiceRequest() async throws {
        let old = preference()
        let storedKey = "ai-models." + Data("alice".utf8).base64EncodedString()
        defaults.set(try JSONEncoder().encode(old), forKey: storedKey)
        try store.saveKey("test-key", provider: .venice, account: "alice")
        XCTAssertEqual(try store.headers(for: "alice")["X-Argo-AI-Model"], old.modelID)
        XCTAssertThrowsError(try store.headers(for: "alice", voiceTurn: true))
        let viewModel = AIModelSettingsViewModel(store: store, api: client())
        viewModel.load()
        XCTAssertFalse(viewModel.preference.consent)
        XCTAssertFalse(viewModel.save())
        viewModel.preference.consent = true
        XCTAssertTrue(viewModel.save())
        XCTAssertEqual(try store.headers(for: "alice", voiceTurn: true)["X-Argo-AI-Model"], old.modelID)
    }

    func testMissingOrRemovedKeyFailsWithoutFallback() throws {
        try configure()
        try store.removeKey(provider: .venice, account: "alice")
        XCTAssertThrowsError(try store.headers(for: "alice"))
        XCTAssertEqual(try store.preference(for: "alice").provider, .venice)
    }

    func testKeychainFailureSurfaces() throws {
        secrets.failWrites = true
        XCTAssertThrowsError(try store.saveKey("key", provider: .venice, account: "alice"))
        secrets.failWrites = false
        try configure()
        secrets.failWrites = true
        XCTAssertThrowsError(try store.removeKey(provider: .venice, account: "alice"))
    }

    func testConsentRequiredForOverrides() {
        for provider in AIProvider.allCases where provider != .managed {
            var value = preference(provider)
            value.consent = false
            XCTAssertThrowsError(try store.save(value, for: "alice"))
        }
    }

    func testOpenAIAndCustomRequireModelForInferenceButNotCatalog() throws {
        for provider in [AIProvider.openai, .custom] {
            let value = preference(provider, model: "", base: "https://example.com/v1")
            try store.saveKey("key", provider: provider, baseURL: value.baseURL, account: "alice")
            XCTAssertThrowsError(try store.save(value, for: "alice"))
            XCTAssertNoThrow(try store.headers(for: "alice", preference: value, catalogOnly: true))
        }
    }

    func testCustomEndpointValidationAndHeaderInjection() throws {
        for url in ["http://example.com", "https://user:pass@example.com", "https://user@example.com",
                    "https://", "https://example.com?secret=x", "https://example.com/#x"] {
            XCTAssertThrowsError(try preference(.custom, base: url).validate(), url)
        }
        XCTAssertNoThrow(try preference(.custom, base: "https://api.example.com/v1").validate())
        XCTAssertThrowsError(try store.saveKey("key\r\nInjected: true", provider: .venice, account: "alice"))
        XCTAssertThrowsError(try preference(model: "model\nInjected").validate())
    }

    func testTextAndCatalogRoutesAttachHeadersButUnrelatedRoutesNeverDo() async throws {
        try configure()
        let api = client()
        let textRoutes = ["/v1/ai/life-story-edition/completed-interview", "/v1/ai/summary", "/v1/ai/chat", "/v1/chat", "/v1/ai/entry-ai",
                          "/v1/ai/entry-map", "/v1/ai/user-facts", "/v1/ai/info-answer", "/v1/ai/voice-turn", "/v1/ai/voice-turn/full"]
        for route in textRoutes {
            try await api.post(path: route, body: ["text": "hello"])
            let request = try XCTUnwrap(AISettingsURLProtocol.requests.last)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Argo-AI-Provider"), "venice")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Argo-AI-Key"), "personal-test-key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Argo-AI-Model"), "model-a")
            XCTAssertEqual(request.url?.host, "proxy.test")
            if route.contains("/voice-turn") { XCTAssertEqual(request.url?.path, "/prefix/v1/ai/voice-turn/selected") }
        }
        for route in ["/v1/ai/transcribe", "/v1/ai/transcribe-clip", "/v1/rag/index", "/v1/rag/search/semantic",
                      "/v1/uploads", "/v1/ai/voice-turn/interview-script", "/v1/ai/chat/other", "/v1/ai/models/other"] {
            try await api.post(path: route, body: ["text": "hello"])
            XCTAssertFalse(AISettingsURLProtocol.requests.last!.allHTTPHeaderFields!.keys.contains { $0.lowercased().hasPrefix("x-argo-ai-") }, route)
        }
        AISettingsURLProtocol.handler = { _ in (200, #"{"models":[{"id":"a"}],"provider":"venice"}"#) }
        let _: AIModelsResponse = try await api.get(path: "/v1/ai/models")
        XCTAssertEqual(AISettingsURLProtocol.requests.last?.value(forHTTPHeaderField: "X-Argo-AI-Key"), "personal-test-key")
        XCTAssertEqual(AISettingsURLProtocol.requests.last?.url?.path, "/prefix/v1/ai/models")
    }

    func testRawUploadsNeverAttachAIHeadersEvenWithTextRoute() async throws {
        try configure()
        struct Reply: Decodable {}
        let _: Reply = try await client().postRaw(path: "/v1/ai/chat", body: Data([1]), contentType: "audio/mp4")
        XCTAssertNil(AISettingsURLProtocol.requests.last?.value(forHTTPHeaderField: "X-Argo-AI-Key"))
    }

    func testExternalAndTraversalRequestsRejectedBeforeNetwork() async throws {
        try configure()
        for path in ["https://evil.test/v1/ai/models", "//evil.test/v1/ai/models", "/../v1/ai/models"] {
            do {
                let _: AIModelsResponse = try await client().get(path: path)
                XCTFail("Expected rejection")
            } catch { }
        }
        XCTAssertTrue(AISettingsURLProtocol.requests.isEmpty)
    }

    func testAccountChangeDuringTokenFetchSendsNothing() async throws {
        try configure()
        let token = AISettingsToken()
        token.onToken = { [identity] _ in identity?.uid = "bob" }
        do {
            try await client(token: token).post(path: "/v1/ai/chat", body: ["text": "private"])
            XCTFail("Expected account change error")
        } catch AIModelSettingsError.accountChanged { }
        XCTAssertTrue(AISettingsURLProtocol.requests.isEmpty)
    }

    func testSearchFromEarlierConversationOwnerCannotUseCurrentAccountsToken() async throws {
        let api = client()
        identity.uid = "bob"
        do {
            try await ProxyAPIClient.$retrievalAccount.withValue("alice") {
                try await api.post(path: "/v1/rag/search", body: ["queryText": "fixture"])
            }
            XCTFail("A search started for another account reached the network")
        } catch AIModelSettingsError.accountChanged {}
        XCTAssertTrue(AISettingsURLProtocol.requests.isEmpty)
    }

    func testAccountChangeBefore401RetryDoesNotSendUnderNewAccount() async throws {
        try configure()
        AISettingsURLProtocol.handler = { [identity] _ in
            identity?.uid = "bob"
            return (401, "{}")
        }
        do {
            try await client().post(path: "/v1/ai/chat", body: ["text": "private"])
            XCTFail("Expected account change error")
        } catch AIModelSettingsError.accountChanged { }
        XCTAssertEqual(AISettingsURLProtocol.requests.count, 1)
    }

    func testProviderErrorNeverRetriesManaged() async throws {
        try configure()
        AISettingsURLProtocol.handler = { _ in (400, #"{"error":"provider failure"}"#) }
        do {
            try await client().post(path: "/v1/ai/summary", body: ["text": "private"])
            XCTFail("Expected provider failure")
        } catch ProxyAPIError.httpError(let status, _) { XCTAssertEqual(status, 400) }
        XCTAssertEqual(AISettingsURLProtocol.requests.count, 1)
    }

    func testPrivacyMetadataIsOptionalAndPreserved() throws {
        let response = try JSONDecoder().decode(AIModelsResponse.self, from: Data(
            #"{"models":[{"id":"a","privacy":"private"},{"id":"b"}],"provider":"venice"}"#.utf8))
        XCTAssertEqual(response.models[0].privacy, "private")
        XCTAssertNil(response.models[1].privacy)
    }

    func testOlderVoiceServerRejectsSelectedRouteWithoutRetryingManaged() async throws {
        try configure()
        AISettingsURLProtocol.handler = { _ in (404, "") }
        do {
            for try await _ in client().streamEvents(path: "/v1/ai/voice-turn", body: ["message": "hello"]) {}
            XCTFail("Expected selected voice to require an updated server")
        } catch ProxyAPIError.selectedVoiceUnavailable {}
        XCTAssertEqual(AISettingsURLProtocol.requests.map { $0.url?.path }, ["/prefix/v1/ai/voice-turn/selected"])
    }

    func testStreamingChatAttachesKeyAndSurfacesInBandError() async throws {
        try configure()
        AISettingsURLProtocol.handler = { _ in (200, "data: {\"delta\":\"hello\"}\n\ndata: {\"error\":\"failed\"}\n\n") }
        var count = 0
        do {
            for try await _ in client().streamEvents(path: "/v1/ai/chat", body: ["text": "hello"]) { count += 1 }
            XCTFail("Expected stream failure")
        } catch ProxyAPIError.httpError(let status, _) { XCTAssertEqual(status, 502) }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(AISettingsURLProtocol.requests.first?.value(forHTTPHeaderField: "X-Argo-AI-Key"), "personal-test-key")
    }

    func testRequestsWithAIHeadersRejectRedirects() throws {
        var request = URLRequest(url: URL(string: "https://proxy.test/v1/ai/chat")!)
        XCTAssertNil(ProxyAPIClient.modelRedirectDelegate(for: request))
        request.setValue("key", forHTTPHeaderField: "X-Argo-AI-Key")
        let delegate = try XCTUnwrap(ProxyAPIClient.modelRedirectDelegate(for: request))
        let response = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: nil,
                                       headerFields: ["Location": "https://external.test"])!
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: request)
        let completed = expectation(description: "redirect rejected")
        delegate.urlSession?(session, task: task, willPerformHTTPRedirection: response,
                             newRequest: URLRequest(url: URL(string: "https://external.test")!)) { forwarded in
            XCTAssertNil(forwarded)
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)
        session.invalidateAndCancel()
    }

    @MainActor
    func testCatalogDraftDoesNotSavePreferenceOrClaimInferenceSuccess() async throws {
        try store.saveKey("key", provider: .openai, account: "alice")
        AISettingsURLProtocol.handler = { _ in (200, #"{"models":[{"id":"gpt-test","privacy":"provider-value"}],"provider":"openai"}"#) }
        let model = AIModelSettingsViewModel(store: store, api: client())
        model.load()
        model.preference = preference(.openai, model: "")
        await model.loadModels()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.models.first?.id, "gpt-test")
        XCTAssertEqual(model.models.first?.privacy, "provider-value")
        XCTAssertTrue(model.message?.contains("not inference") == true)
        XCTAssertEqual(try store.preference(for: "alice").provider, .managed)
        XCTAssertFalse(model.save())
        model.preference.modelID = "gpt-test"
        XCTAssertTrue(model.save())
    }

    @MainActor
    func testScreenAccountReloadClearsDraftSecretsAndProviderChangeRevokesConsent() async throws {
        try configure()
        let model = AIModelSettingsViewModel(store: store, api: client())
        model.load()
        XCTAssertTrue(model.preference.consent)
        model.keyInput = "unsaved-key"
        model.preference.provider = .together
        model.destinationChanged()
        XCTAssertEqual(model.keyInput, "")
        XCTAssertFalse(model.preference.consent)
        XCTAssertFalse(model.hasSavedKey)
        model.keyInput = "another-unsaved-key"
        identity.uid = "bob"
        model.load()
        XCTAssertEqual(model.keyInput, "")
        XCTAssertEqual(model.preference.provider, .managed)
        XCTAssertFalse(model.hasSavedKey)
    }

    @MainActor
    func testCatalogProviderMismatchIsError() async throws {
        try configure()
        AISettingsURLProtocol.handler = { _ in (200, #"{"models":[{"id":"x"}],"provider":"together"}"#) }
        let model = AIModelSettingsViewModel(store: store, api: client())
        model.load()
        await model.loadModels()
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.models.isEmpty)
    }

    @MainActor
    func testBundledVeniceModelsAreAvailableImmediatelyWithoutKeyOrNetwork() {
        let model = AIModelSettingsViewModel(store: store, api: nil)
        model.load()
        model.preference.provider = .venice
        model.destinationChanged()
        XCTAssertFalse(model.hasSavedKey)
        XCTAssertFalse(model.veniceModels.isEmpty, "Shared Venice JSON must be in the app bundle")
        XCTAssertEqual(Set(model.veniceModels.map(\.id)).count, model.veniceModels.count)
        XCTAssertTrue(model.veniceModels.allSatisfy { !$0.name.isEmpty })
        XCTAssertEqual(model.veniceCatalogDate.count, 10)
        XCTAssertTrue(AISettingsURLProtocol.requests.isEmpty)
    }

    @MainActor
    func testVeniceCatalogDoesNotReplaceAnExistingIDAndSavesChosenID() throws {
        try configure(model: "previous-model")
        let model = AIModelSettingsViewModel(store: store, api: client())
        model.load()
        XCTAssertEqual(model.preference.modelID, "previous-model")
        let selected = try XCTUnwrap(model.veniceModels.first?.id)
        model.preference.modelID = selected
        XCTAssertTrue(model.save())
        XCTAssertEqual(try store.headers(for: "alice")["X-Argo-AI-Model"], selected)
    }

    @MainActor
    func testAuthenticatedVeniceModelsReplaceSnapshotIncludingEmptyCatalog() async throws {
        try configure()
        let model = AIModelSettingsViewModel(store: store, api: client())
        model.load()
        AISettingsURLProtocol.handler = { _ in (200, #"{"models":[{"id":"account-model"}],"provider":"venice"}"#) }
        await model.loadModels()
        XCTAssertTrue(model.hasLoadedModels)
        XCTAssertEqual(model.veniceModels.map(\.id), ["account-model"])
        AISettingsURLProtocol.handler = { _ in (200, #"{"models":[],"provider":"venice"}"#) }
        await model.loadModels()
        XCTAssertTrue(model.hasLoadedModels)
        XCTAssertTrue(model.veniceModels.isEmpty)
        XCTAssertEqual(model.preference.modelID, "model-a")
    }
}
