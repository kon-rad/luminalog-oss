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
        case .httpError(let statusCode, _):
            return "The server returned an error (\(statusCode))."
        case .selectedVoiceUnavailable:
            return "The server does not yet support your selected voice conversation model."
        case .emptyResponse:
            return "The server returned an empty response."
        }
    }

    /// HTTP 413 — the request body exceeded the server's limit. This is a
    /// DETERMINISTIC failure for a given payload (retrying the same bytes always
    /// fails), so callers treat it as terminal rather than re-uploading forever.
    var isPayloadTooLarge: Bool {
        if case .httpError(let statusCode, _) = self, statusCode == 413 { return true }
        return false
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

    private let baseURL: URL
    private let tokenProvider: TokenProvider
    private let session: URLSession
    private let transientRetry: TransientRetryPolicy
    let modelSettings: AIModelSettingsStore?

    /// DRY client-side backstop for AI routes: when the server 403s with a
    /// consent error (Task 8 gates AI routes on server-recorded consent),
    /// re-sync consent locally then retry the request exactly once. Settable
    /// after init (rather than injected via `init`) to break the
    /// `ConsentService` <-> `ProxyAPIClient` construction cycle — `AppServices.live()`
    /// wires this in after both are built. `nil` means no recovery is attempted
    /// (e.g. in test/mock wiring), and the 403 surfaces as `ProxyAPIError.httpError` as before.
    var consentRecovery: (() async throws -> Void)?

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

    /// Check a draft selection without activating it for inference.
    func loadAIModels(preference: AIModelPreference, accountID: String?) async throws -> AIModelsResponse {
        let path = "/v1/ai/models"
        let request = try await makeBodylessRequest(path: path, method: "GET", expectedAccountID: accountID,
                                                   modelPreference: preference)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retry = try await makeBodylessRequest(path: path, method: "GET", forceRefresh: true,
                                                     expectedAccountID: accountID, modelPreference: preference)
            (data, response) = try await session.data(for: retry, delegate: Self.modelRedirectDelegate(for: retry))
        }
        try checkAccount(accountID)
        try Self.validate(response: response, data: data)
        return try decoder.decode(AIModelsResponse.self, from: data)
    }

    /// POST a JSON body and decode a JSON response.
    func post<T: Decodable>(path: String, body: some Encodable) async throws -> T {
        let data = try await postData(path: path, body: body)
        return try decoder.decode(T.self, from: data)
    }

    /// POST a JSON body, ignoring the response payload.
    func post(path: String, body: some Encodable) async throws {
        _ = try await postData(path: path, body: body)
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
        let request = try await makeBodylessRequest(path: path, method: "DELETE", expectedAccountID: accountID)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retry = try await makeBodylessRequest(path: path, method: "DELETE", forceRefresh: true, expectedAccountID: accountID)
            (data, response) = try await session.data(for: retry, delegate: Self.modelRedirectDelegate(for: retry))
        }
        try Self.validate(response: response, data: data)
    }

    /// GET a path (query string allowed) and decode a JSON response.
    /// Retries exactly once with a force-refreshed token on HTTP 401.
    func get<T: Decodable>(path: String) async throws -> T {
        let accountID = Self.retrievalAccount ?? modelSettings?.accountID
        let request = try await makeBodylessRequest(path: path, method: "GET", expectedAccountID: accountID)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retry = try await makeBodylessRequest(path: path, method: "GET", forceRefresh: true, expectedAccountID: accountID)
            (data, response) = try await session.data(for: retry, delegate: Self.modelRedirectDelegate(for: retry))
        }
        try Self.validate(response: response, data: data)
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
        for attempt in 1...attempts {
            let isLast = attempt == attempts
            do {
                let (data, response) = try await rawRequestWithAuthRecovery(
                    path: path, body: body, contentType: contentType
                )
                if !isLast, Self.isTransientStatus(response) {
                    // Drain nothing (buffered Data), back off, and retry.
                    await transientRetry.sleep(transientRetry.backoff(attempt))
                    continue
                }
                try Self.validate(response: response, data: data)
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
    /// validating — the transient-retry loop decides whether to retry or surface it.
    private func rawRequestWithAuthRecovery(
        path: String, body: Data, contentType: String
    ) async throws -> (Data, URLResponse) {
        let request = try await makeRawRequest(path: path, body: body, contentType: contentType)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))

        // On 401, retry exactly once with a force-refreshed token.
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retry = try await makeRawRequest(
                path: path, body: body, contentType: contentType, forceRefresh: true
            )
            (data, response) = try await session.data(for: retry, delegate: Self.modelRedirectDelegate(for: retry))
        }

        // On 403 with a consent error, re-sync consent and retry exactly once.
        if let recovery = consentRecovery, Self.isConsentDenied(response: response, data: data) {
            try await recovery()
            let retry = try await makeRawRequest(path: path, body: body, contentType: contentType)
            (data, response) = try await session.data(for: retry, delegate: Self.modelRedirectDelegate(for: retry))
        }

        return (data, response)
    }

    private func makeRawRequest(
        path: String,
        body: Data,
        contentType: String,
        forceRefresh: Bool = false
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
        request.httpBody = body
        return request
    }

    private func postData(path: String, body: some Encodable) async throws -> Data {
        let accountID = Self.retrievalAccount ?? modelSettings?.accountID
        let request = try await makeRequest(path: path, body: body, expectedAccountID: accountID)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))

        // On 401, retry exactly once with a force-refreshed token.
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retryRequest = try await makeRequest(path: path, body: body, forceRefresh: true, expectedAccountID: accountID)
            (data, response) = try await session.data(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
        }

        // On 403 with a consent error, re-sync consent and retry exactly once.
        if let recovery = consentRecovery, Self.isConsentDenied(response: response, data: data) {
            try await recovery()
            let retryRequest = try await makeRequest(path: path, body: body, expectedAccountID: accountID)
            (data, response) = try await session.data(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
        }

        try checkAccount(accountID)
        try Self.validate(response: response, data: data)
        return data
    }

    private func putData(path: String, body: some Encodable) async throws -> Data {
        let accountID = modelSettings?.accountID
        let request = try await makeRequest(path: path, body: body, method: "PUT", expectedAccountID: accountID)
        var (data, response) = try await session.data(for: request, delegate: Self.modelRedirectDelegate(for: request))

        // On 401, retry exactly once with a force-refreshed token.
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            let retryRequest = try await makeRequest(
                path: path, body: body, method: "PUT", forceRefresh: true,
                expectedAccountID: accountID
            )
            (data, response) = try await session.data(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
        }

        // On 403 with a consent error, re-sync consent and retry exactly once.
        if let recovery = consentRecovery, Self.isConsentDenied(response: response, data: data) {
            try await recovery()
            let retryRequest = try await makeRequest(path: path, body: body, method: "PUT", expectedAccountID: accountID)
            (data, response) = try await session.data(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
        }

        try Self.validate(response: response, data: data)
        return data
    }

    // MARK: - SSE streaming

    /// POST a JSON body and stream the SSE response, yielding the payload of
    /// each `data:` line. A `[DONE]` sentinel terminates the stream.
    func streamEvents(path: String, body: some Encodable, forAccount owner: String? = nil) -> AsyncThrowingStream<String, Error> {
        let accountID = modelSettings == nil ? nil : (owner ?? modelSettings?.accountID)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = try await self.makeRequest(path: path, body: body, expectedAccountID: accountID)
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

                    var (bytes, response) = try await self.session.bytes(for: request, delegate: Self.modelRedirectDelegate(for: request))

                    // On 401, retry exactly once with a force-refreshed token.
                    if (response as? HTTPURLResponse)?.statusCode == 401 {
                        var retryRequest = try await self.makeRequest(
                            path: path, body: body, forceRefresh: true,
                            expectedAccountID: accountID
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
                            var retryRequest = try await self.makeRequest(path: path, body: body, expectedAccountID: accountID)
                            retryRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                            (bytes, response) = try await self.session.bytes(for: retryRequest, delegate: Self.modelRedirectDelegate(for: retryRequest))
                        }
                    }

                    if let http = response as? HTTPURLResponse,
                       !(200..<300).contains(http.statusCode) {
                        if http.statusCode == 404, http.url?.path.hasSuffix("/voice-turn/selected") == true {
                            throw ProxyAPIError.selectedVoiceUnavailable
                        }
                        throw ProxyAPIError.httpError(statusCode: http.statusCode, body: "")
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
        expectedAccountID: String?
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
        modelPreference: AIModelPreference? = nil
    ) async throws -> URLRequest {
        let url = try proxyURL(path: path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        // Same generous budget as `makeRequest`, so a poll gets what the POST that
        // started it got.
        request.timeoutInterval = 120
        try checkAccount(expectedAccountID)
        let token = try await tokenProvider.idToken(forceRefresh: forceRefresh)
        try checkAccount(expectedAccountID)
        try attachModelHeaders(to: &request, path: path, accountID: expectedAccountID, preference: modelPreference)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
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
                "/v1/ai/voice-turn", "/v1/ai/voice-turn/full", "/v1/ai/chat", "/v1/chat"].contains(parts.path)
    }

    private func attachModelHeaders(to request: inout URLRequest, path: String, accountID: String?, preference: AIModelPreference? = nil) throws {
        guard Self.isModelSettingsRoute(path: path, method: request.httpMethod ?? "GET"),
              let modelSettings else { return }
        let route = URLComponents(string: path)?.path
        let voiceTurn = route == "/v1/ai/voice-turn" || route == "/v1/ai/voice-turn/full"
        let headers = try modelSettings.headers(for: accountID, preference: preference,
                                               catalogOnly: request.httpMethod == "GET", voiceTurn: voiceTurn)
        if voiceTurn, !headers.isEmpty {
            request.url = try proxyURL(path: "/v1/ai/voice-turn/selected")
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    static func modelRedirectDelegate(for request: URLRequest) -> URLSessionTaskDelegate? {
        let hasSettings = request.allHTTPHeaderFields?.keys.contains { $0.lowercased().hasPrefix("x-argo-ai-") } == true
        return hasSettings ? AIModelRedirectGuard.shared : nil
    }

    /// True when the response is a 403 whose body mentions "consent" — the
    /// shape the server (Task 8) uses to signal `requireAiConsent` failed.
    /// Shared by the buffered-`Data` request paths (`streamEvents` sniffs the
    /// byte stream directly since it has no buffered body to inspect).
    private static func isConsentDenied(response: URLResponse, data: Data) -> Bool {
        (response as? HTTPURLResponse)?.statusCode == 403
            && String(data: data, encoding: .utf8)?.contains("consent") == true
    }

    /// HTTP statuses that are "busy, try again" — safe to retry. 4xx (e.g. 400)
    /// is a request problem and must NOT be retried; 401/403 have their own
    /// dedicated single-shot recovery and are handled before we get here.
    private static let transientStatuses: Set<Int> = [429, 500, 502, 503, 504]

    private static func isTransientStatus(_ response: URLResponse) -> Bool {
        guard let code = (response as? HTTPURLResponse)?.statusCode else { return false }
        return transientStatuses.contains(code)
    }

    /// Network-level failures worth retrying (timeouts, dropped/unreachable
    /// connections) — as opposed to programming errors or cancellation.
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
