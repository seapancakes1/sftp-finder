import XCTest
@testable import MoorMinecraft

final class ModrinthClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient() -> ModrinthClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        return ModrinthClient(session: session, userAgent: "MoorTests/0.0 (test@example.com)")
    }

    // MARK: - version_file 404 → nil

    func testLookupVersionBySHA1Returns404AsNil() async throws {
        StubURLProtocol.responses[urlMatching: "version_file/"] = (404, Data())
        let client = makeClient()
        let result = try await client.lookupVersionBySHA1("abc123")
        XCTAssertNil(result)
    }

    // MARK: - UA header propagates

    func testRequestsIncludeUserAgentHeader() async throws {
        StubURLProtocol.responses[urlMatching: "version_file/"] = (404, Data())
        let client = makeClient()
        _ = try await client.lookupVersionBySHA1("abc")
        let request = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MoorTests/0.0 (test@example.com)")
    }

    // MARK: - 429 retry with Retry-After

    func testHandlesRateLimitOnFirstResponse() async throws {
        let versionPayload = """
        { "id": "V1", "project_id": "P1", "game_versions": [], "loaders": [], "files": [] }
        """
        let projectPayload = """
        { "id": "P1", "slug": "sodium", "title": "Sodium", "server_side": "unsupported", "client_side": "required" }
        """
        StubURLProtocol.scripted = [
            (429, Data(), ["Retry-After": "0"]),
            (200, Data(versionPayload.utf8), ["Content-Type": "application/json"]),
            (200, Data(projectPayload.utf8), ["Content-Type": "application/json"])
        ]
        let client = makeClient()
        let result = try await client.lookupVersionBySHA1("abc")
        XCTAssertEqual(result?.projectID, "P1")
        XCTAssertEqual(result?.serverSide, "unsupported")
    }

    // MARK: - Happy path version + project chain

    func testLookupReturnsFullSummary() async throws {
        let versionPayload = """
        { "id": "V1", "project_id": "P1", "game_versions": ["1.20.1"], "loaders": ["fabric"], "files": [] }
        """
        let projectPayload = """
        { "id": "P1", "slug": "iris", "title": "Iris Shaders", "server_side": "unsupported", "client_side": "required" }
        """
        StubURLProtocol.scripted = [
            (200, Data(versionPayload.utf8), ["Content-Type": "application/json"]),
            (200, Data(projectPayload.utf8), ["Content-Type": "application/json"])
        ]
        let client = makeClient()
        let result = try await client.lookupVersionBySHA1("somehash")
        XCTAssertEqual(result?.projectID, "P1")
        XCTAssertEqual(result?.slug, "iris")
        XCTAssertEqual(result?.title, "Iris Shaders")
        XCTAssertEqual(result?.serverSide, "unsupported")
        XCTAssertEqual(result?.versionID, "V1")
    }
}

// MARK: - URLProtocol stub

final class StubURLProtocol: URLProtocol {
    // Scripted responses: popped in order (FIFO). For tests that need
    // sequential 429 → 200 flows.
    nonisolated(unsafe) static var scripted: [(status: Int, body: Data, headers: [String: String])] = []
    // Pattern-matched responses: URL substring → response.
    nonisolated(unsafe) static var responses: [String: (Int, Data)] = [:]
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request

        let status: Int
        let body: Data
        let headers: [String: String]

        if !Self.scripted.isEmpty {
            let next = Self.scripted.removeFirst()
            status = next.status
            body = next.body
            headers = next.headers
        } else if let url = request.url?.absoluteString,
                  let matched = Self.responses.first(where: { url.contains($0.key) }) {
            status = matched.value.0
            body = matched.value.1
            headers = ["Content-Type": "application/json"]
        } else {
            status = 500
            body = Data()
            headers = [:]
        }

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func reset() {
        scripted.removeAll()
        responses.removeAll()
        lastRequest = nil
    }
}

// Subscript helper for pattern-match-keyed response dictionary.
extension Dictionary where Key == String, Value == (Int, Data) {
    subscript(urlMatching pattern: String) -> (Int, Data)? {
        get { self[pattern] }
        set { self[pattern] = newValue }
    }
}
