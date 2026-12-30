import XCTest
@testable import LuminaLog

private final class AllowanceTokenProvider: TokenProvider {
    func idToken(forceRefresh: Bool) async throws -> String { "test-token" }
}

/// Records the allowance headers of every request and answers with a queued
/// status and body (200 `{}` when the queue is empty).
private final class AllowanceURLProtocol: URLProtocol {

    struct Seen: Equatable {
        var query: String? = nil
        var fresh: Bool = false
        var path: String
        var capabilities: String?
        var origin: String?
        var operationId: String?
    }

    nonisolated(unsafe) static var seen: [Seen] = []
    nonisolated(unsafe) static var responses: [(status: Int, body: String)] = []
    private static let lock = NSLock()

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        seen = []
        responses = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.seen.append(Seen(
            query: request.url?.query,
            fresh: request.cachePolicy == .reloadIgnoringLocalCacheData,
            path: request.url?.path ?? "",
            capabilities: request.value(forHTTPHeaderField: "X-Argo-Capabilities"),
            origin: request.value(forHTTPHeaderField: "X-Argo-AI-Origin"),
            operationId: request.value(forHTTPHeaderField: "X-Argo-Operation-Id")
        ))
        let next = Self.responses.isEmpty ? (status: 200, body: "{}") : Self.responses.removeFirst()
        Self.lock.unlock()

        let response = HTTPURLResponse(
            url: request.url!, statusCode: next.status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(next.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct AllowanceEmptyBody: Encodable {}

/// Collects refusals reported by the client, from whatever thread it uses.
private final class RefusalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AllowanceRefusal] = []
    func add(_ refusal: AllowanceRefusal) { lock.lock(); values.append(refusal); lock.unlock() }
    var all: [AllowanceRefusal] { lock.lock(); defer { lock.unlock() }; return values }
}

/// The request tags of the allowance contract, and what a 402 turns into.
final class ProxyAPIClientAllowanceTests: XCTestCase {

    private static let exhausted =
        #"{"error":"allowance_exhausted","tier":"pro","remainingCredits":0,"resetsAtMs":1768435200000,"upgradeTier":"pro_plus"}"#
    private static let reserved = #"{"error":"allowance_reserved","tier":"pro"}"#
    private static let proRequired = #"{"error":"pro_required"}"#

    override func setUp() {
        super.setUp()
        AllowanceURLProtocol.reset()
    }

    private func makeClient(retry: TransientRetryPolicy = .default) -> ProxyAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AllowanceURLProtocol.self]
        return ProxyAPIClient(
            baseURL: URL(string: "https://example.test")!,
            tokenProvider: AllowanceTokenProvider(),
            session: URLSession(configuration: config),
            transientRetry: retry
        )
    }

    private func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
        var out: [String] = []
        for try await value in stream { out.append(value) }
        return out
    }

    @MainActor
    func testUsageRefreshAfterPreRollout404() async throws {
        let transport = AllowanceService.Transport.live(api: makeClient())
        AllowanceURLProtocol.responses = [
            (404, "Not Found"),
            (200, #"{"measuredPeriod":{"startMs":1,"endMs":2,"manual":0.072765,"automatic":0},"items":[{"id":"a","atMs":1,"feature":"info_answer","origin":"user","model":null,"credits":0.072765}],"nextBefore":null}"#)
        ]
        do {
            _ = try await transport.fetchUsage(50, nil)
            XCTFail("Expected the first request to fail")
        } catch ProxyAPIError.httpError(statusCode: 404, body: _) {}
        let page = try await transport.fetchUsage(50, nil)
        XCTAssertEqual(page.measuredPeriod?.total, 0.072765)
        XCTAssertEqual(page.items.first?.credits, 0.072765)
        XCTAssertEqual(AllowanceURLProtocol.seen.count, 2)
        XCTAssertTrue(AllowanceURLProtocol.seen.allSatisfy {
            $0.path == "/v1/credits/usage" && $0.query == "limit=50" && $0.fresh
        })
    }

    // MARK: - Headers

    func testAICompletionRefreshesOncePerResponseWithoutCreditsLoop() async throws {
        let client = makeClient()
        let completed = expectation(description: "Normal and streaming requests")
        completed.expectedFulfillmentCount = 2
        completed.assertForOverFulfill = true
        client.onAICompletion = { completed.fulfill() }
        try await client.post(path: "/v1/ai/chat", body: AllowanceEmptyBody())
        _ = try await collect(client.streamEvents(path: "/v1/ai/chat", body: AllowanceEmptyBody()))
        let _: [String: String] = try await client.get(path: "/v1/credits")
        await fulfillment(of: [completed], timeout: 1)
    }

    func testEveryRequestCarriesTheCapability() async throws {
        let client = makeClient()
        try await client.post(path: "/v1/ai/chat", body: AllowanceEmptyBody())
        try await client.put(path: "/v1/consent", body: AllowanceEmptyBody())
        let _: [String: String] = try await client.get(path: "/v1/credits")
        try await client.delete(path: "/v1/rag/delete?journalId=j1")
        let _: [String: String] = try await client.postRaw(
            path: "/v1/ai/transcribe-clip", body: Data([1]), contentType: "audio/wav")
        _ = try await collect(client.streamEvents(path: "/v1/ai/chat", body: AllowanceEmptyBody()))

        XCTAssertEqual(AllowanceURLProtocol.seen.count, 6)
        XCTAssertTrue(AllowanceURLProtocol.seen.allSatisfy { $0.capabilities == "credits" })
    }

    func testAIRequestsCarryAnOperationIdAndOthersDoNot() async throws {
        let client = makeClient()
        try await client.post(path: "/v1/ai/chat", body: AllowanceEmptyBody())
        try await client.post(path: "/v1/rag/search", body: AllowanceEmptyBody())
        try await client.put(path: "/v1/consent", body: AllowanceEmptyBody())

        let seen = AllowanceURLProtocol.seen
        XCTAssertNotNil(seen[0].operationId.flatMap(UUID.init(uuidString:)))
        XCTAssertNotNil(seen[1].operationId.flatMap(UUID.init(uuidString:)))
        // Two separate actions get two ids.
        XCTAssertNotEqual(seen[0].operationId, seen[1].operationId)
        XCTAssertNil(seen[2].operationId)
        XCTAssertNil(seen[2].origin)
    }

    func testAUserCallHasNoOriginHeader() async throws {
        let client = makeClient()
        try await client.post(path: "/v1/ai/chat", body: AllowanceEmptyBody())
        XCTAssertEqual(AllowanceURLProtocol.seen.map(\.origin), [nil])
    }

    func testABackgroundCallIsTagged() async throws {
        let client = makeClient()
        try await AIRequestContext.$origin.withValue(.background) {
            try await client.post(path: "/v1/ai/user-facts", body: AllowanceEmptyBody())
            try await client.put(path: "/v1/rag/index", body: AllowanceEmptyBody())
            _ = try await self.collect(client.streamEvents(path: "/v1/ai/chat", body: AllowanceEmptyBody()))
            // Not an AI route: the capability only.
            try await client.put(path: "/v1/consent", body: AllowanceEmptyBody())
        }
        XCTAssertEqual(AllowanceURLProtocol.seen.map(\.origin), ["background", "background", "background", nil])
    }

    func testABoundOperationIdIsSentOnEveryCallOfTheAction() async throws {
        let client = makeClient()
        let id = UUID().uuidString
        try await AIRequestContext.$operationId.withValue(id) {
            try await client.post(path: "/v1/rag/search", body: AllowanceEmptyBody())
            _ = try await self.collect(client.streamEvents(path: "/v1/ai/chat", body: AllowanceEmptyBody()))
        }
        XCTAssertEqual(AllowanceURLProtocol.seen.map(\.operationId), [id, id])
    }

    func testTheOperationIdIsReusedAcrossATokenRetry() async throws {
        AllowanceURLProtocol.responses = [(401, "{}"), (200, "{}")]
        let client = makeClient()
        try await client.post(path: "/v1/ai/chat", body: AllowanceEmptyBody())

        let seen = AllowanceURLProtocol.seen
        XCTAssertEqual(seen.count, 2)
        XCTAssertNotNil(seen[0].operationId)
        XCTAssertEqual(seen[0].operationId, seen[1].operationId)
    }

    func testTheOperationIdIsReusedAcrossATransientRetry() async throws {
        AllowanceURLProtocol.responses = [(503, "{}"), (200, "{}")]
        let client = makeClient(retry: TransientRetryPolicy(attempts: 2, backoff: { _ in 0 }, sleep: { _ in }))
        let _: [String: String] = try await client.postRaw(
            path: "/v1/ai/transcribe-clip", body: Data([1]), contentType: "audio/wav")

        let seen = AllowanceURLProtocol.seen
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen[0].operationId, seen[1].operationId)
    }

    // MARK: - 402 mapping

    func testExhaustedOnAUserCallIsReportedAndThrown() async {
        AllowanceURLProtocol.responses = [(402, Self.exhausted)]
        let client = makeClient()
        let box = RefusalBox()
        client.onRefusal = { box.add($0) }

        do {
            try await client.post(path: "/v1/ai/chat", body: AllowanceEmptyBody())
            XCTFail("expected a 402")
        } catch {
            let refusal = (error as? ProxyAPIError)?.allowanceRefusal
            XCTAssertEqual(refusal?.reason, .allowanceExhausted)
            XCTAssertEqual(refusal?.upgradeTier, .proPlus)
        }
        XCTAssertEqual(box.all.map(\.reason), [.allowanceExhausted])
    }

    func testProRequiredOnAUserCallIsReported() async {
        AllowanceURLProtocol.responses = [(402, Self.proRequired), (402, Self.proRequired), (402, Self.proRequired)]
        let client = makeClient()
        let box = RefusalBox()
        client.onRefusal = { box.add($0) }

        // Routes that had no subscription gate before: voice turn (a stream),
        // hosted speech and handwriting transcription.
        do { _ = try await collect(client.streamEvents(path: "/v1/ai/voice-turn", body: AllowanceEmptyBody())); XCTFail() } catch {
            XCTAssertEqual((error as? ProxyAPIError)?.allowanceRefusal?.reason, .proRequired)
        }
        do { _ = try await client.postForData(path: "/v1/ai/voice-speech", body: AllowanceEmptyBody()); XCTFail() } catch {
            XCTAssertEqual((error as? ProxyAPIError)?.allowanceRefusal?.reason, .proRequired)
        }
        do {
            let _: [String: String] = try await client.postRaw(
                path: "/v1/ai/transcribe-handwriting?prompt=v2&models=server", body: Data([1]), contentType: "image/jpeg")
            XCTFail()
        } catch {
            XCTAssertEqual((error as? ProxyAPIError)?.allowanceRefusal?.reason, .proRequired)
        }
        XCTAssertEqual(box.all.map(\.reason), [.proRequired, .proRequired, .proRequired])
    }

    func testAStreamed402KeepsItsBody() async {
        AllowanceURLProtocol.responses = [(402, Self.exhausted)]
        let client = makeClient()
        let box = RefusalBox()
        client.onRefusal = { box.add($0) }

        do {
            _ = try await collect(client.streamEvents(path: "/v1/ai/chat", body: AllowanceEmptyBody()))
            XCTFail("expected a 402")
        } catch {
            XCTAssertEqual((error as? ProxyAPIError)?.allowanceRefusal?.resetsAtMs, 1_768_435_200_000)
        }
        XCTAssertEqual(box.all.count, 1)
    }

    func testAnyRefusalOfABackgroundCallIsQuiet() async {
        AllowanceURLProtocol.responses = [(402, Self.exhausted), (402, Self.proRequired), (402, Self.reserved)]
        let client = makeClient()
        let box = RefusalBox()
        client.onRefusal = { box.add($0) }

        for _ in 0..<3 {
            do {
                try await AIRequestContext.$origin.withValue(.background) {
                    try await client.post(path: "/v1/ai/entry-ai", body: AllowanceEmptyBody())
                }
                XCTFail("expected a 402")
            } catch {
                // Still thrown, so the caller stops; nothing is raised.
                XCTAssertNotNil((error as? ProxyAPIError)?.allowanceRefusal)
            }
        }
        XCTAssertTrue(box.all.isEmpty)
    }

    func testReservedIsQuietEvenOnAUserCall() async {
        AllowanceURLProtocol.responses = [(402, Self.reserved)]
        let client = makeClient()
        let box = RefusalBox()
        client.onRefusal = { box.add($0) }
        do { try await client.post(path: "/v1/ai/chat", body: AllowanceEmptyBody()); XCTFail() } catch {}
        XCTAssertTrue(box.all.isEmpty)
    }

    func testACallWithItsOwnFallbackRaisesNothing() async {
        AllowanceURLProtocol.responses = [(402, Self.exhausted)]
        let client = makeClient()
        let box = RefusalBox()
        client.onRefusal = { box.add($0) }
        do {
            try await AIRequestContext.$presentsRefusal.withValue(false) {
                _ = try await client.postForData(path: "/v1/ai/voice-speech", body: AllowanceEmptyBody())
            }
            XCTFail()
        } catch {}
        XCTAssertTrue(box.all.isEmpty)
        // It is still a call the person started: no background tag.
        XCTAssertEqual(AllowanceURLProtocol.seen.map(\.origin), [nil])
    }

    func testAnUnknown402IsNotReported() async {
        AllowanceURLProtocol.responses = [(402, #"{"error":"something_new"}"#)]
        let client = makeClient()
        let box = RefusalBox()
        client.onRefusal = { box.add($0) }
        do { try await client.post(path: "/v1/ai/chat", body: AllowanceEmptyBody()); XCTFail() } catch {
            guard case ProxyAPIError.httpError(402, _) = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(box.all.isEmpty)
    }

    func testShouldPresentRule() {
        let user = AIRequestTag(origin: .user, operationId: "o", presentsRefusal: true)
        let background = AIRequestTag(origin: .background, operationId: "o", presentsRefusal: true)
        XCTAssertTrue(ProxyAPIClient.shouldPresent(AllowanceRefusal(reason: .allowanceExhausted), tag: user))
        XCTAssertTrue(ProxyAPIClient.shouldPresent(AllowanceRefusal(reason: .proRequired), tag: user))
        XCTAssertFalse(ProxyAPIClient.shouldPresent(AllowanceRefusal(reason: .allowanceReserved), tag: user))
        XCTAssertFalse(ProxyAPIClient.shouldPresent(AllowanceRefusal(reason: .allowanceExhausted), tag: background))
        XCTAssertFalse(ProxyAPIClient.shouldPresent(AllowanceRefusal(reason: .proRequired), tag: background))
    }

    // MARK: - Automatic processing switch

    func testPausedAutomaticGenerationNeverReachesTheNetwork() async {
        let client = makeClient()
        client.automaticProcessingPaused = { true }
        let box = RefusalBox()
        client.onRefusal = { box.add($0) }

        do {
            try await AIRequestContext.$origin.withValue(.background) {
                try await client.post(path: "/v1/ai/entry-ai", body: AllowanceEmptyBody())
            }
            XCTFail("expected the call to be refused on the device")
        } catch {
            XCTAssertEqual((error as? ProxyAPIError)?.allowanceRefusal?.reason, .allowanceReserved)
        }
        do {
            try await AIRequestContext.$origin.withValue(.background) {
                _ = try await self.collect(client.streamEvents(path: "/v1/ai/chat", body: AllowanceEmptyBody()))
            }
            XCTFail("expected the stream to be refused on the device")
        } catch {}
        XCTAssertTrue(AllowanceURLProtocol.seen.isEmpty)
        XCTAssertTrue(box.all.isEmpty)
    }

    func testThePauseLeavesUserCallsAndIndexingAlone() async throws {
        let client = makeClient()
        client.automaticProcessingPaused = { true }

        try await client.post(path: "/v1/ai/entry-ai", body: AllowanceEmptyBody())
        try await AIRequestContext.$origin.withValue(.background) {
            try await client.put(path: "/v1/rag/index", body: AllowanceEmptyBody())
        }
        XCTAssertEqual(AllowanceURLProtocol.seen.map(\.path), ["/v1/ai/entry-ai", "/v1/rag/index"])
    }

    func testRouteClassification() {
        XCTAssertTrue(ProxyAPIClient.isAIRoute(path: "/v1/ai/chat"))
        XCTAssertTrue(ProxyAPIClient.isAIRoute(path: "/v1/ai/transcribe-handwriting?prompt=v2&models=server"))
        XCTAssertTrue(ProxyAPIClient.isAIRoute(path: "/v1/rag/index"))
        XCTAssertTrue(ProxyAPIClient.isAIRoute(path: "/v1/chat"))
        XCTAssertFalse(ProxyAPIClient.isAIRoute(path: "/v1/credits"))
        XCTAssertFalse(ProxyAPIClient.isAIRoute(path: "/v1/media/upload-urls"))
        XCTAssertTrue(ProxyAPIClient.isPausableRoute(path: "/v1/ai/user-facts"))
        XCTAssertFalse(ProxyAPIClient.isPausableRoute(path: "/v1/rag/index"))
    }
}
