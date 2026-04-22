import XCTest
@testable import MoorCore

final class URLParserTests: XCTestCase {
    func testParsesFullSFTPURL() {
        let parsed = ConnectionURLParser.parse("sftp://alice@example.com:2222/srv/www")
        XCTAssertEqual(parsed?.networkProtocol, .sftp)
        XCTAssertEqual(parsed?.host, "example.com")
        XCTAssertEqual(parsed?.port, 2222)
        XCTAssertEqual(parsed?.username, "alice")
        XCTAssertEqual(parsed?.path, "/srv/www")
    }

    func testDefaultsPortFromScheme() {
        XCTAssertEqual(ConnectionURLParser.parse("sftp://host")?.port, 22)
        XCTAssertEqual(ConnectionURLParser.parse("ftp://host")?.port, 21)
        XCTAssertEqual(ConnectionURLParser.parse("ftps://host")?.port, 990)
    }

    func testBareUserHostDefaultsToSFTP() {
        let parsed = ConnectionURLParser.parse("bob@prod.example.net")
        XCTAssertEqual(parsed?.networkProtocol, .sftp)
        XCTAssertEqual(parsed?.host, "prod.example.net")
        XCTAssertEqual(parsed?.username, "bob")
        XCTAssertEqual(parsed?.port, 22)
        XCTAssertNil(parsed?.path)
    }

    func testUnknownSchemeFallsBackToSFTP() {
        XCTAssertEqual(ConnectionURLParser.parse("webdav://host")?.networkProtocol, .sftp)
    }

    func testEmptyAndWhitespaceReturnNil() {
        XCTAssertNil(ConnectionURLParser.parse(""))
        XCTAssertNil(ConnectionURLParser.parse("   "))
    }

    func testPercentEncodedUsernameDecodes() {
        let parsed = ConnectionURLParser.parse("sftp://alice%40corp@host")
        XCTAssertEqual(parsed?.username, "alice@corp")
    }
}
