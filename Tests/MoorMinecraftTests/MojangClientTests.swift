import XCTest
@testable import MoorMinecraft

final class MojangClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient() -> MojangClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return MojangClient(
            session: URLSession(configuration: config),
            baseURL: URL(string: "https://api.mojang.com/")!
        )
    }

    func test_successfulLookupReturnsDashedUUID() async throws {
        let body = #"{"id":"069a79f444e94726a5befca90e38aaf5","name":"Notch"}"#
        StubURLProtocol.responses[urlMatching: "users/profiles/minecraft/Notch"] = (200, Data(body.utf8))
        let profile = try await makeClient().lookup(username: "Notch")
        XCTAssertEqual(profile.name, "Notch")
        XCTAssertEqual(profile.uuid, "069a79f4-44e9-4726-a5be-fca90e38aaf5")
    }

    func test_mojangCaseCorrectsTheName() async throws {
        // User types lowercase; Mojang returns canonical capitalization.
        let body = #"{"id":"069a79f444e94726a5befca90e38aaf5","name":"Notch"}"#
        StubURLProtocol.responses[urlMatching: "users/profiles/minecraft/notch"] = (200, Data(body.utf8))
        let profile = try await makeClient().lookup(username: "notch")
        XCTAssertEqual(profile.name, "Notch", "client must use Mojang's canonical casing")
    }

    func test_404ReturnsNotFound() async {
        StubURLProtocol.responses[urlMatching: "users/profiles"] = (404, Data())
        do {
            _ = try await makeClient().lookup(username: "NonExistent")
            XCTFail("expected notFound")
        } catch let err as MojangClient.LookupError {
            XCTAssertEqual(err, .notFound)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func test_204OrEmptyBodyTreatedAsNotFound() async {
        StubURLProtocol.responses[urlMatching: "users/profiles"] = (200, Data())
        do {
            _ = try await makeClient().lookup(username: "GhostUser")
            XCTFail("expected notFound")
        } catch let err as MojangClient.LookupError {
            XCTAssertEqual(err, .notFound)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func test_malformedJSONThrows() async {
        StubURLProtocol.responses[urlMatching: "users/profiles"] = (200, Data("not json".utf8))
        do {
            _ = try await makeClient().lookup(username: "Notch")
            XCTFail("expected malformedResponse")
        } catch let err as MojangClient.LookupError {
            XCTAssertEqual(err, .malformedResponse)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func test_rejectsInvalidUsernameBeforeNetwork() async {
        // Must reject without a network call — burns rate limit on typos.
        do {
            _ = try await makeClient().lookup(username: "a")  // too short
            XCTFail("expected invalidUsername")
        } catch let err as MojangClient.LookupError {
            XCTAssertEqual(err, .invalidUsername)
        } catch {
            XCTFail("unexpected: \(error)")
        }
        XCTAssertNil(StubURLProtocol.lastRequest, "no network call expected")
    }

    func test_rejectsUsernameWithSpecialChars() async {
        do {
            _ = try await makeClient().lookup(username: "Not ch!")
            XCTFail("expected invalidUsername")
        } catch let err as MojangClient.LookupError {
            XCTAssertEqual(err, .invalidUsername)
        } catch {
            XCTFail("unexpected: \(error)")
        }
    }

    func test_acceptsUsernameWithUnderscore() async throws {
        let body = #"{"id":"11111111222233334444555555555555","name":"cool_user"}"#
        StubURLProtocol.responses[urlMatching: "users/profiles"] = (200, Data(body.utf8))
        let profile = try await makeClient().lookup(username: "cool_user")
        XCTAssertEqual(profile.name, "cool_user")
    }

    func test_formatDashedUUIDAcceptsAlreadyDashed() {
        // Idempotent — if Mojang ever returns a dashed UUID, we
        // shouldn't double up.
        let dashed = MojangClient.formatDashedUUID("069a79f4-44e9-4726-a5be-fca90e38aaf5")
        XCTAssertEqual(dashed, "069a79f4-44e9-4726-a5be-fca90e38aaf5")
    }

    func test_formatDashedUUIDHandlesBareHex() {
        let dashed = MojangClient.formatDashedUUID("069a79f444e94726a5befca90e38aaf5")
        XCTAssertEqual(dashed, "069a79f4-44e9-4726-a5be-fca90e38aaf5")
    }
}
