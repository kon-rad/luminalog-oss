import XCTest
@testable import LuminaLog

private final class ConsentHeaderTokenProvider: TokenProvider {
    func idToken(forceRefresh: Bool) async throws -> String { "test-token" }
}

/// Records the consent header of every request it serves.
private final class HeaderCapturingURLProtocol: URLProtocol {

    nonisolated(unsafe) static var seen: [String?] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.append(request.value(forHTTPHeaderField: ProxyAPIClient.consentHeader))
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct ConsentHeaderEmptyBody: Encodable {}

/// The client states the consent it holds on every request, so the server does
/// not have to read the stored consent each time.
final class ProxyAPIClientConsentHeaderTests: XCTestCase {

    override func setUp() {
        super.setUp()
        HeaderCapturingURLProtocol.seen = []
    }

    private func makeClient() -> ProxyAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeaderCapturingURLProtocol.self]
        return ProxyAPIClient(
            baseURL: URL(string: "https://example.test")!,
            tokenProvider: ConsentHeaderTokenProvider(),
            session: URLSession(configuration: config)
        )
    }

    func testJSONAndRawRequestsCarryTheHeaderWhenConsentIsGiven() async throws {
        let client = makeClient()
        client.aiConsentGranted = { true }

        try await client.post(path: "/v1/ai/chat", body: ConsentHeaderEmptyBody())
        _ = try await client.postForData(path: "/v1/ai/voice-speech", body: ConsentHeaderEmptyBody())
        let _: [String: String] = try await client.postRaw(path: "/v1/ai/transcribe-clip", body: Data([1]), contentType: "audio/wav")

        XCTAssertEqual(HeaderCapturingURLProtocol.seen.count, 3)
        XCTAssertTrue(HeaderCapturingURLProtocol.seen.allSatisfy { $0 == "granted" })
    }

    func testNoHeaderWithoutConsent() async throws {
        let client = makeClient()
        client.aiConsentGranted = { false }
        try await client.post(path: "/v1/ai/chat", body: ConsentHeaderEmptyBody())
        XCTAssertEqual(HeaderCapturingURLProtocol.seen, [nil])
    }

    func testNoHeaderWhenTheConsentSourceIsNotWired() async throws {
        let client = makeClient()
        try await client.post(path: "/v1/ai/chat", body: ConsentHeaderEmptyBody())
        XCTAssertEqual(HeaderCapturingURLProtocol.seen, [nil])
    }

    func testHeaderFollowsConsentAsItChanges() async throws {
        let client = makeClient()
        var granted = false
        client.aiConsentGranted = { granted }
        try await client.post(path: "/v1/ai/chat", body: ConsentHeaderEmptyBody())
        granted = true
        try await client.post(path: "/v1/ai/chat", body: ConsentHeaderEmptyBody())
        XCTAssertEqual(HeaderCapturingURLProtocol.seen, [nil, "granted"])
    }
}
