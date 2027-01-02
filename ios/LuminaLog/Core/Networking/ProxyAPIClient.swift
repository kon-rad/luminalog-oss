import Foundation

/// Supplies the Firebase ID token attached to every proxy request.
/// A protocol so the client is testable without Firebase.
protocol TokenProvider: AnyObject {
    /// Returns a valid ID token, forcing a refresh against the auth backend
    /// when `forceRefresh` is true (used to recover from HTTP 401s).
    func idToken(forceRefresh: Bool) async throws -> String
}

/// Errors surfaced by `ProxyAPIClient`.
enum ProxyAPIError: LocalizedError {
    case invalidURL(String)
    case httpError(statusCode: Int, body: String)
    case emptyResponse
    case selectedVoiceUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidURL(let path):
            return "Invalid API path: \(path)"
        case .httpError(let statusCode, let body):
            // A 402 the app understands reads as a sentence, since many screens
            // print this text as it is.
            if let refusal = AllowanceRefusal.decode(statusCode: statusCode, body: body) {
                return refusal.message
            }
            return "The server returned an error (\(statusCode))."
        case .selectedVoiceUnavailable:
            return "The server does not yet support your selected voice conversation model."
        case .emptyResponse:
            return "The server returned an empty response."
        }
    }

    /// HTTP 413, the request body exceeded the server's limit. This is a
    /// DETERMINISTIC failure for a given payload (retrying the same bytes always
    /// fails), so callers treat it as terminal rather than re-uploading forever.
    var isPayloadTooLarge: Bool {
        if case .httpError(let statusCode, _) = self, statusCode == 413 { return true }
        return false
    }

    /// The decoded 402 body when the server refused a hosted AI call for the
    /// subscription or the monthly allowance; nil for every other error.
    var allowanceRefusal: AllowanceRefusal? {
        guard case .httpError(let statusCode, let body) = self else { return nil }
        return AllowanceRefusal.decode(statusCode: statusCode, body: body)
    }

    /// Thrown without a network call for an automatic AI call while the person
    /// has automatic processing switched off. Shaped like the server's refusal
    /// of an automatic call, so every caller that already stops quietly on that
    /// one stops quietly on this one too.
    static var automaticProcessingPaused: ProxyAPIError {
        .httpError(statusCode: 402, body: #"{"error":"allowance_reserved"}"#)
    }
}

/// The allowance tags of one client call: who started it and its operation id.
/// Built once per call and reused for every retry inside it.
struct AIRequestTag: Equatable, Sendable {
    var origin: AIRequestOrigin
    var operationId: String
    var presentsRefusal: Bool

    /// Reads the task-local context; makes an operation id when none is bound.
    static func current() -> AIRequestTag {
        AIRequestTag(
            origin: AIRequestContext.origin,
            operationId: AIRequestContext.operationId ?? UUID().uuidString,
            presentsRefusal: AIRequestContext.presentsRefusal
        )
    }
}

/// Bounded exponential-backoff retry for transient failures on the raw-bytes
/// (audio transcription) path. Injectable so tests run with zero delay.
struct TransientRetryPolicy {
    /// Total attempts including the first (so `3` = 1 try + 2 retries).
    var attempts: Int
    /// Backoff before the retry that FOLLOWS the given 1-based attempt, in nanoseconds.
    var backoff: (Int) -> UInt64
    /// Suspends for the given nanoseconds (real `Task.sleep` in production).
    var sleep: (UInt64) async -> Void

    static let `default` = TransientRetryPolicy(
        attempts: 3,
        backoff: { attempt in UInt64(250_000_000) << (attempt - 1) }, // 250ms, 500ms
        sleep: { ns in try? await Task.sleep(nanoseconds: ns) }
    )
}

/// Thin JSON/SSE client for the Argo proxy API (spec §4).
/// Attaches `Authorization: Bearer <Firebase ID token>` to every call and
/// retries exactly once with a force-refreshed token on HTTP 401.
final class ProxyAPIClient {

    /// Preserve the owner of a journal query across the asynchronous semantic
    /// index and its proxy transport, including token refresh and consent retries.
    @TaskLocal static var retrievalAccount: String?

    /// Set for search and retrieval requests. A consent refusal on those must be
    /// shown to the user, never answered by writing consent to the server.
    @TaskLocal static var suppressConsentRecovery = false

    private let baseURL: URL
    private let tokenProvider: TokenProvider
    private let session: URLSession
    private let transientRetry: TransientRetryPolicy
    let modelSettings: AIModelSettingsStore?

    /// DRY client-side backstop for AI routes: when the server 403s with a
    /// consent error (Task 8 gates AI routes on server-recorded consent),
    /// re-sync consent locally then retry the request exactly once. Settable
    /// after init (rather than injected via `init`) to break the
    /// `ConsentService` <-> `ProxyAPIClient` construction cycle, `AppServices.live()`
    /// wires this in after both are built. `nil` means no recovery is attempted
    /// (e.g. in test/mock wiring), and the 403 surfaces as `ProxyAPIError.httpError` as before.
    var consentRecovery: (() async throws -> Void)?

    /// Header that tells the server the user accepted AI data sharing on this
    /// device. The server then skips its per-request read of the stored consent,
    /// so a database outage no longer refuses every AI request. Sent only when
    /// the local consent flag is set; without it the server reads the stored
    /// consent as it does for app versions that predate the consent screen.
    static let consentHeader = "X-Argo-AI-Consent"
    static let consentGrantedValue = "granted"

    /// Reads the local consent flag. Settable after init for the same reason as
    /// `consentRecovery`. `nil` (tests, mocks) sends no header.
    var aiConsentGranted: (() -> Bool)?

    private func attachConsent(to request: inout URLRequest) {
        guard aiConsentGranted?() == true else { return }
        request.setValue(Self.consentGrantedValue, forHTTPHeaderField: Self.consentHeader)
    }

    // MARK: - Allowance headers and refusals

    /// Tells the server this build understands the allowance 402 bodies. Sent
    /// on every request.
    static let capabilitiesHeader = "X-Argo-Capabilities"
    static let capabilitiesValue = "credits"
    /// `background` on a call the person did not start. Absent means `user`.
    static let originHeader = "X-Argo-AI-Origin"
    /// One UUID per action, the same on every retry of it.
    static let operationIdHeader = "X-Argo-Operation-Id"

    /// Called when the server refuses a call the person asked for: the app
    /// raises the paywall (`pro_required`) or the allowance screen
    /// (`allowance_exhausted`). Never called for an automatic call, for
    /// `allowance_reserved`, or for a call that opted out. May run off the main
    /// actor. Settable after init like `consentRecovery`; nil raises nothing.
    var onRefusal: ((AllowanceRefusal) -> Void)?
    var onAICompletion: (() -> Void)?

    /// True while the person has automatic processing switched off. Settable
    /// after init; nil (tests, mocks) never pauses.
    var automaticProcessingPaused: (() -> Bool)?

    /// Routes that make a hosted AI call and so carry the origin and operation id.
    static func isAIRoute(path: String) -> Bool {
        guard let parts = URLComponents(string: path) else { return false }
        return parts.path.hasPrefix("/v1/ai/") || parts.path.hasPrefix("/v1/rag/")
            || parts.path == "/v1/chat" || parts.path.hasPrefix("/v1/chat/")
    }

    /// Automatic generation the person can switch off. Indexing (`/v1/rag/`)
    /// is left running: there is no catch-up for a missed index write.
    static func isPausableRoute(path: String) -> Bool {
        guard let parts = URLComponents(string: path) else { return false }
        return parts.path.hasPrefix("/v1/ai/")
    }

    /// The tags for one client call. Throws, before any network use, when this
    /// is an automatic generation call and the person switched those off.
    private func requestTag(path: String, tag: AIRequestTag = .current()) throws -> AIRequestTag {
        if tag.origin == .background, Self.isPausableRoute(path: path), automaticProcessingPaused?() == true {
            throw ProxyAPIError.automaticProcessingPaused
        }
        return tag
    }

    private func attachAllowanceHeaders(to request: inout URLRequest, path: String, tag: AIRequestTag) {
        request.setValue(Self.capabilitiesValue, forHTTPHeaderField: Self.capabilitiesHeader)
        guard Self.isAIRoute(path: path) else { return }
        request.setValue(tag.operationId, forHTTPHeaderField: Self.operationIdHeader)
        if tag.origin == .background {
            request.setValue(AIRequestOrigin.background.rawValue, forHTTPHeaderField: Self.originHeader)
        }
    }

    /// Whether a refusal raises a screen: only for a call the person asked for,
    /// and never for the reserve (an automatic call's own refusal).
    static func shouldPresent(_ refusal: AllowanceRefusal, tag: AIRequestTag) -> Bool {
        tag.origin == .user && tag.presentsRefusal && refusal.reason != .allowanceReserved
    }

    private func reportRefusal(statusCode: Int, body: String, tag: AIRequestTag) {
        guard let refusal = AllowanceRefusal.decode(statusCode: statusCode, body: body),
              Self.shouldPresent(refusal, tag: tag) else { return }
        onRefusal?(refusal)
    }

    /// `validate`, after telling the app about a 402 it should show.
    private func check(response: URLResponse, data: Data, tag: AIRequestTag) throws {
        if let http = response as? HTTPURLResponse, http.statusCode == 402 {
            reportRefusal(statusCode: 402, body: String(data: data, encoding: .utf8) ?? "", tag: tag)
        }
        try Self.validate(response: response, data: data)
        if let path = response.url?.path, Self.isAIRoute(path: path) { onAICompletion?() }
    }

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(
        baseURL: URL,
        tokenProvider: TokenProvider,
        session: URLSession = .shared,
        transientRetry: TransientRetryPolicy = .default,
        modelSettings: AIModelSettingsStore? = nil
    ) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.session = session
        self.transientRetry = transientRetry
        self.modelSettings = modelSettings
    }

    // MARK: - Request / response

    /// POST a JSON body and decode a JSON response.
    func post<T: Decodable>(path: String, body: some Encodable) async throws -> T {
        let data = try await postData(path: path, body: body)
        return try decoder.decode(T.self, from: data)
    }

    /// POST a JSON body, ignoring the response payload.
    func post(path: String, body: some Encodable) async throws {
        _ = try await postData(path: path, body: body)
    }

    /// POST a JSON body and return the raw response bytes (for audio).
    func postForData(path: String, body: some Encodable) async throws -> Data {
        try await postData(path: path, body: body)
    }

    /// PUT a JSON body and decode a JSON response.
    func put<T: Decodable>(path: String, body: some Encodable) async throws -> T {
        let data = try await putData(path: path, body: body)
        return try decoder.decode(T.self, from: data)
    }

    /// PUT a JSON body, ignoring the response payload.
    func put(path: String, body: some Encodable) async throws {
        _ = try await putData(path: path, body: body)
    }

    /// DELETE a path (query string allowed), ignoring the response payload.
    /// Retries exactly once with a force-refreshed token on HTTP 401.
    func delete(path: String) async throws {
        let accountID = modelSettings?.accountID
        let tag = try requestTag(path: path)
        let request = try await makeBodylessRequest(path: path, method: "DELETE", expectedAccountID: accountID, tag: tag)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retry = try await makeBodylessRequest(path: path, method: "DELETE", forceRefresh: true, expectedAccountID: accountID, tag: tag)
            (data, response) = try await session.data(for: retry, delegate: Self.modelRedirectDelegate(for: retry))
        }
        try check(response: response, data: data, tag: tag)
    }

    /// GET a path (query string allowed) and decode a JSON response.
    /// Retries exactly once with a force-refreshed token on HTTP 401.
    func get<T: Decodable>(path: String) async throws -> T {
        let accountID = Self.retrievalAccount ?? modelSettings?.accountID
        let tag = try requestTag(path: path)
        let request = try await makeBodylessRequest(path: path, method: "GET", expectedAccountID: accountID, tag: tag)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retry = try await makeBodylessRequest(path: path, method: "GET", forceRefresh: true, expectedAccountID: accountID, tag: tag)
            (data, response) = try await session.data(for: retry, delegate: Self.modelRedirectDelegate(for: retry))
        }
        try check(response: response, data: data, tag: tag)
        return try decoder.decode(T.self, from: data)
    }

    /// POST raw bytes with an explicit content type and decode a JSON response.
    /// Used for binary uploads (e.g. audio clips) that aren't JSON-encoded.
    func postRaw<T: Decodable>(path: String, body: Data, contentType: String) async throws -> T {
        let data = try await postRawData(path: path, body: body, contentType: contentType)
        return try decoder.decode(T.self, from: data)
    }

    private func postRawData(path: String, body: Data, contentType: String) async throws -> Data {
        // Transcription is a slow, network-heavy call that intermittently fails
        // transiently (mobile-network drops, upstream 429/5xx). Retry the whole
        // request with backoff so one blip doesn't strand a voice entry. The 401
        // token-refresh and 403 consent-resync sub-retries live inside a single
        // attempt and don't consume the transient budget.
        let attempts = max(1, transientRetry.attempts)
        // One tag for the whole call, so every retry carries the same operation id.
        let tag = try requestTag(path: path)
        for attempt in 1...attempts {
            let isLast = attempt == attempts
            do {
                let (data, response) = try await rawRequestWithAuthRecovery(
                    path: path, body: body, contentType: contentType, tag: tag
                )
                if !isLast, Self.isTransientStatus(response) {
                    // Drain nothing (buffered Data), back off, and retry.
                    await transientRetry.sleep(transientRetry.backoff(attempt))
                    continue
                }
                try check(response: response, data: data, tag: tag)
                return data
            } catch let error where !isLast && Self.isTransientError(error) {
                await transientRetry.sleep(transientRetry.backoff(attempt))
                continue
            }
        }
        // Unreachable: the final attempt either returns or throws above.
        throw ProxyAPIError.emptyResponse
    }

    /// One raw POST with the existing single-shot 401 (token refresh) and 403
    /// (consent re-sync) recovery. Returns the final `(data, response)` without
    /// validating, the transient-retry loop decides whether to retry or surface it.
    private func rawRequestWithAuthRecovery(
        path: String, body: Data, contentType: String, tag: AIRequestTag
    ) async throws -> (Data, URLResponse) {
        let request = try await makeRawRequest(path: path, body: body, contentType: contentType, tag: tag)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))

        // On 401, retry exactly once with a force-refreshed token.
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retry = try await makeRawRequest(
                path: path, body: body, contentType: contentType, forceRefresh: true, tag: tag
            )
            (data, response) = try await session.data(for: retry, delegate: Self.modelRedirectDelegate(for: retry))
        }

        // On 403 with a consent error, re-sync consent and retry exactly once.
        if let recovery = consentRecovery, Self.isConsentDenied(response: response, data: data) {
            try await recovery()
            let retry = try await makeRawRequest(path: path, body: body, contentType: contentType, tag: tag)
            (data, response) = try await session.data(for: retry, delegate: Self.modelRedirectDelegate(for: retry))
        }

        return (data, response)
    }

    private func makeRawRequest(
        path: String,
        body: Data,
        contentType: String,
        forceRefresh: Bool = false,
        tag: AIRequestTag
    ) async throws -> URLRequest {
        let url = try proxyURL(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        // Transcribing a whole recording can legitimately take longer than the 60s
        // URLRequest default; bound it generously so a slow-but-working request
        // isn't cut short into a spurious timeout.
        // The handwriting provider has a 120-second server deadline. Allow time
        // for its response to reach the client instead of racing that deadline.
        request.timeoutInterval = path == "/v1/ai/transcribe-handwriting" ? 150 : 120
        let token = try await tokenProvider.idToken(forceRefresh: forceRefresh)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        attachConsent(to: &request)
        attachAllowanceHeaders(to: &request, path: path, tag: tag)
        request.httpBody = body
        return request
    }

    func personalSpeech(_ body: PersonalSpeechPacket.Request, owner: String) async throws -> Data {
        let path = "/v1/ai/personal-speech"
        guard baseURL.scheme == "https", baseURL.host == "api.luminalog.com",
              aiConsentGranted?() == true else { throw URLError(.userAuthenticationRequired) }
        var request = try await makeRequest(path: path, body: body, expectedAccountID: owner,
                                            tag: requestTag(path: path))
        try Task.checkCancellation()
        request.timeoutInterval = body.op == "key" ? 2 : 6
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request, delegate: AIModelRedirectGuard.shared)
        try checkAccount(owner)
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private func postData(path: String, body: some Encodable) async throws -> Data {
        let accountID = Self.retrievalAccount ?? modelSettings?.accountID
        let tag = try requestTag(path: path)
        let request = try await makeRequest(path: path, body: body, expectedAccountID: accountID, tag: tag)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))

        // On 401, retry exactly once with a force-refreshed token.
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retryRequest = try await makeRequest(path: path, body: body, forceRefresh: true, expectedAccountID: accountID, tag: tag)
            (data, response) = try await session.data(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
        }

        // On 403 with a consent error, re-sync consent and retry exactly once.
        if !Self.suppressConsentRecovery, let recovery = consentRecovery, Self.isConsentDenied(response: response, data: data) {
            try await recovery()
            let retryRequest = try await makeRequest(path: path, body: body, expectedAccountID: accountID, tag: tag)
            (data, response) = try await session.data(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
        }

        try checkAccount(accountID)
        try check(response: response, data: data, tag: tag)
        return data
    }

    private func putData(path: String, body: some Encodable) async throws -> Data {
        let accountID = modelSettings?.accountID
        let tag = try requestTag(path: path)
        let request = try await makeRequest(path: path, body: body, method: "PUT", expectedAccountID: accountID, tag: tag)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))

        // On 401, retry exactly once with a force-refreshed token.
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retryRequest = try await makeRequest(
                path: path, body: body, method: "PUT", forceRefresh: true,
                expectedAccountID: accountID, tag: tag
            )
            (data, response) = try await session.data(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
        }

        // On 403 with a consent error, re-sync consent and retry exactly once.
        if let recovery = consentRecovery, Self.isConsentDenied(response: response, data: data) {
            try await recovery()
            let retryRequest = try await makeRequest(path: path, body: body, method: "PUT", expectedAccountID: accountID, tag: tag)
            (data, response) = try await session.data(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
        }

        try check(response: response, data: data, tag: tag)
        return data
    }

    // MARK: - SSE streaming

    /// POST a JSON body and stream the SSE response, yielding the payload of
    /// each `data:` line. A `[DONE]` sentinel terminates the stream.
    func streamEvents(path: String, body: some Encodable, forAccount owner: String? = nil) -> AsyncThrowingStream<String, Error> {
        let accountID = modelSettings == nil ? nil : (owner ?? modelSettings?.accountID)
        // Read here, in the caller's task, so the tags do not depend on how the
        // stream's own task is created.
        let callerTag = AIRequestTag.current()
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let tag = try self.requestTag(path: path, tag: callerTag)
                    var request = try await self.makeRequest(path: path, body: body, expectedAccountID: accountID, tag: tag)
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                    var (bytes, response) = try await self.session.bytes(for: request, delegate: Self.modelRedirectDelegate(for: request))

                    // On 401, retry exactly once with a force-refreshed token.
                    if (response as? HTTPURLResponse)?.statusCode == 401 {
                        var retryRequest = try await self.makeRequest(
                            path: path, body: body, forceRefresh: true,
                            expectedAccountID: accountID, tag: tag
                        )
                        retryRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                        (bytes, response) = try await self.session.bytes(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
                    }

                    // On 403 with a consent error, re-sync consent and retry exactly once.
                    // The SSE transport only exposes a byte stream (no buffered `Data`), so
                    // sniff the body for "consent" by draining and re-decoding the first
                    // chunk of lines rather than the raw response body used elsewhere.
                    if let recovery = self.consentRecovery,
                       (response as? HTTPURLResponse)?.statusCode == 403 {
                        var sniffed = ""
                        for try await line in bytes.lines {
                            sniffed += line
                            if sniffed.count > 4096 { break }
                        }
                        if sniffed.contains("consent") {
                            try await recovery()
                            var retryRequest = try await self.makeRequest(path: path, body: body, expectedAccountID: accountID, tag: tag)
                            retryRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                            (bytes, response) = try await self.session.bytes(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
                        }
                    }

                    if let http = response as? HTTPURLResponse,
                       !(200..<300).contains(http.statusCode) {
                        if http.statusCode == 404, http.url?.path.hasSuffix("/voice-turn/selected") == true {
                            throw ProxyAPIError.selectedVoiceUnavailable
                        }
                        // A 402 carries the reason the call was refused. Read the
                        // short JSON body so the app can show the right screen.
                        var refusalBody = ""
                        if http.statusCode == 402 {
                            for try await line in bytes.lines {
                                refusalBody += line
                                if refusalBody.count > 4096 { break }
                            }
                            self.reportRefusal(statusCode: 402, body: refusalBody, tag: tag)
                        }
                        throw ProxyAPIError.httpError(statusCode: http.statusCode, body: refusalBody)
                    }

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst("data:".count)
                            .trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        if Self.isModelSettingsRoute(path: path, method: "POST"),
                           let data = payload.data(using: .utf8),
                           let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           event["error"] != nil {
                            throw ProxyAPIError.httpError(statusCode: 502, body: "")
                        }
                        if !payload.isEmpty { continuation.yield(payload) }
                    }
                    if Self.isAIRoute(path: path) { self.onAICompletion?() }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Helpers

    private func makeRequest(
        path: String,
        body: some Encodable,
        method: String = "POST",
        forceRefresh: Bool = false,
        expectedAccountID: String?,
        tag: AIRequestTag
    ) async throws -> URLRequest {
        // Append to the base URL's path so a base URL with a path prefix
        // (e.g. https://api.example.com/luminalog) is preserved. Route
        // constants use a leading "/" which appendingPathComponent handles.
        let url = try proxyURL(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // AI routes legitimately take longer than URLSession's 60s default, and a
        // spurious timeout on a working request looks exactly like a broken feature.
        // Matches `makeRawRequest`.
        request.timeoutInterval = 120
        try checkAccount(expectedAccountID)
        let token = try await tokenProvider.idToken(forceRefresh: forceRefresh)
        try checkAccount(expectedAccountID)
        try attachModelHeaders(to: &request, path: path, accountID: expectedAccountID)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        attachConsent(to: &request)
        attachAllowanceHeaders(to: &request, path: path, tag: tag)
        request.httpBody = try encoder.encode(body)
        return request
    }

    /// Builds a bodyless authenticated request, preserving query parameters
    /// and the configured proxy's path prefix.
    private func makeBodylessRequest(
        path: String,
        method: String,
        forceRefresh: Bool = false,
        expectedAccountID: String?,
        tag: AIRequestTag
    ) async throws -> URLRequest {
        let url = try proxyURL(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        // Never reuse a previous account's credit response or a pre-rollout 404.
        if method == "GET", url.path == "/v1/credits" || url.path == "/v1/credits/usage" {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        // Same generous budget as `makeRequest`, so a poll gets what the POST that
        // started it got.
        request.timeoutInterval = 120
        try checkAccount(expectedAccountID)
        let token = try await tokenProvider.idToken(forceRefresh: forceRefresh)
        try checkAccount(expectedAccountID)
        try attachModelHeaders(to: &request, path: path, accountID: expectedAccountID)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        attachConsent(to: &request)
        attachAllowanceHeaders(to: &request, path: path, tag: tag)
        return request
    }

    private func checkAccount(_ expected: String?) throws {
        guard modelSettings?.accountID == expected else { throw AIModelSettingsError.accountChanged }
    }

    private func proxyURL(path: String) throws -> URL {
        guard let parts = URLComponents(string: path), parts.scheme == nil, parts.host == nil,
              !path.hasPrefix("//"), parts.fragment == nil,
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw ProxyAPIError.invalidURL(path)
        }
        var url = URLComponents(url: baseURL.appendingPathComponent(parts.path), resolvingAgainstBaseURL: true)!
        url.percentEncodedQuery = parts.percentEncodedQuery
        return url.url!
    }

    static func isModelSettingsRoute(path: String, method: String) -> Bool {
        guard let parts = URLComponents(string: path), parts.scheme == nil, parts.host == nil else { return false }
        if method == "GET" { return parts.path == "/v1/ai/models" }
        guard method == "POST" else { return false }
        return ["/v1/ai/life-story-edition/completed-interview", "/v1/ai/life-story-edition", "/v1/ai/summary", "/v1/ai/entry-ai", "/v1/ai/entry-map",
                "/v1/ai/daily-prompt", "/v1/ai/daily-report", "/v1/ai/daily-mirror",
                "/v1/ai/daily-encouragements", "/v1/ai/user-facts", "/v1/ai/info-answer",
                "/v1/ai/voice-turn/search-plan", "/v1/ai/voice-turn", "/v1/ai/voice-turn/full", "/v1/ai/chat", "/v1/chat"].contains(parts.path)
    }

    private func attachModelHeaders(to request: inout URLRequest, path: String, accountID: String?) throws {
        guard Self.isModelSettingsRoute(path: path, method: request.httpMethod ?? "GET"),
              let modelSettings else { return }
        let headers = try modelSettings.headers(for: accountID)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    static func modelRedirectDelegate(for request: URLRequest) -> URLSessionTaskDelegate? {
        let hasSettings = request.allHTTPHeaderFields?.keys.contains { $0.lowercased().hasPrefix("x-argo-ai-") } == true
        return hasSettings || request.url?.path.hasSuffix("/ai/chat/image") == true ? AIModelRedirectGuard.shared : nil
    }

    /// True when the response is a 403 whose body mentions "consent", the
    /// shape the server (Task 8) uses to signal `requireAiConsent` failed.
    /// Shared by the buffered-`Data` request paths (`streamEvents` sniffs the
    /// byte stream directly since it has no buffered body to inspect).
    private static func isConsentDenied(response: URLResponse, data: Data) -> Bool {
        (response as? HTTPURLResponse)?.statusCode == 403
            && String(data: data, encoding: .utf8)?.contains("consent") == true
    }

    /// HTTP statuses that are "busy, try again", safe to retry. 4xx (e.g. 400)
    /// is a request problem and must NOT be retried; 401/403 have their own
    /// dedicated single-shot recovery and are handled before we get here.
    private static let transientStatuses: Set<Int> = [429, 500, 502, 503, 504]

    private static func isTransientStatus(_ response: URLResponse) -> Bool {
        guard let code = (response as? HTTPURLResponse)?.statusCode else { return false }
        return transientStatuses.contains(code)
    }

    /// Network-level failures worth retrying (timeouts, dropped/unreachable
    /// connections), as opposed to programming errors or cancellation.
    private static func isTransientError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet,
             .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    private static func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw ProxyAPIError.httpError(
                statusCode: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? ""
            )
        }
    }
}

/// A proxy redirect must never forward a personal provider key to another URL.
private final class AIModelRedirectGuard: NSObject, URLSessionTaskDelegate {
    static let shared = AIModelRedirectGuard()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
