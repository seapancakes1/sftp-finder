import XCTest
import FileProvider
@testable import MoorCore

final class RemotePathTests: XCTestCase {
    func testNormalizeCollapsesAndPrefixes() {
        XCTAssertEqual(RemotePath.normalize(""), "/")
        XCTAssertEqual(RemotePath.normalize("/"), "/")
        XCTAssertEqual(RemotePath.normalize("srv/www"), "/srv/www")
        XCTAssertEqual(RemotePath.normalize("/srv/www/"), "/srv/www")
        XCTAssertEqual(RemotePath.normalize("//srv//www///"), "/srv/www")
    }

    func testIdentifierRoundTrip() {
        XCTAssertEqual(RemotePath.identifier(for: "/"), .rootContainer)
        XCTAssertEqual(RemotePath.identifier(for: "/srv/www").rawValue, "/srv/www")
    }

    func testParentAndFilename() {
        XCTAssertEqual(RemotePath.parent(of: "/srv/www/index.html"), "/srv/www")
        XCTAssertEqual(RemotePath.parent(of: "/srv"), "/")
        XCTAssertEqual(RemotePath.parent(of: "/"), "/")
        XCTAssertEqual(RemotePath.filename(of: "/srv/www/index.html"), "index.html")
        XCTAssertEqual(RemotePath.filename(of: "/"), "/")
    }

    func testAppending() {
        XCTAssertEqual(RemotePath.appending("foo", to: "/"), "/foo")
        XCTAssertEqual(RemotePath.appending("foo.txt", to: "/srv/www"), "/srv/www/foo.txt")
        XCTAssertEqual(RemotePath.appending("/bar", to: "/srv"), "/srv/bar")
    }

    func testPathFromRootIdentifierUsesConfiguredRoot() {
        XCTAssertEqual(RemotePath.path(from: .rootContainer, rootPath: "/var/www"), "/var/www")
        XCTAssertEqual(RemotePath.path(from: .workingSet, rootPath: "/srv"), "/srv")
        let custom = NSFileProviderItemIdentifier(rawValue: "/srv/www/foo.txt")
        XCTAssertEqual(RemotePath.path(from: custom, rootPath: "/"), "/srv/www/foo.txt")
    }
}
