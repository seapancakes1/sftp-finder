import XCTest
@testable import MoorCore

final class RemotePathTests: XCTestCase {
    func testNormalizeCollapsesAndPrefixes() {
        XCTAssertEqual(RemotePath.normalize(""), "/")
        XCTAssertEqual(RemotePath.normalize("/"), "/")
        XCTAssertEqual(RemotePath.normalize("srv/www"), "/srv/www")
        XCTAssertEqual(RemotePath.normalize("/srv/www/"), "/srv/www")
        XCTAssertEqual(RemotePath.normalize("//srv//www///"), "/srv/www")
    }

    func testNormalizeKeepsWhitespaceInNames() {
        XCTAssertEqual(RemotePath.normalize("/d/ "), "/d/ ")
        XCTAssertEqual(RemotePath.normalize("/srv/a "), "/srv/a ")
        XCTAssertEqual(RemotePath.filename(of: "/d/ "), " ")
        XCTAssertEqual(RemotePath.filename(of: "/srv/a "), "a ")
        XCTAssertEqual(RemotePath.parent(of: "/d/ "), "/d")
        XCTAssertEqual(RemotePath.appending("a ", to: "/srv"), "/srv/a ")
        XCTAssertEqual(RemotePath.normalizeUserInput("  /srv/mc/ \n"), "/srv/mc")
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

    func testResolvingALinkTarget() {
        XCTAssertEqual(RemotePath.resolve("b.txt", against: "/srv/a"), "/srv/a/b.txt")
        XCTAssertEqual(RemotePath.resolve("../real/b.txt", against: "/srv/a"), "/srv/real/b.txt")
        XCTAssertEqual(RemotePath.resolve("./x//y/", against: "/srv"), "/srv/x/y")
        XCTAssertEqual(RemotePath.resolve("/etc/../opt/f", against: "/srv"), "/opt/f")
        XCTAssertEqual(RemotePath.resolve("../../../f", against: "/srv"), "/f")
        XCTAssertEqual(RemotePath.resolve("..", against: "/"), "/")
    }
}
