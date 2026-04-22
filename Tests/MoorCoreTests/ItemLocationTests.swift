import XCTest
import FileProvider
@testable import MoorCore

final class ItemLocationTests: XCTestCase {
    private let serverID = UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")!

    func testMoorRootEncodesToRootContainer() {
        XCTAssertEqual(ItemLocation.moorRoot.identifier, .rootContainer)
    }

    func testRootContainerDecodesToMoorRoot() {
        XCTAssertEqual(ItemLocation.decode(.rootContainer), .moorRoot)
        XCTAssertEqual(ItemLocation.decode(.workingSet), .moorRoot)
    }

    func testServerRootRoundTrip() {
        let loc = ItemLocation.serverRoot(serverID: serverID)
        XCTAssertEqual(ItemLocation.decode(loc.identifier), loc)
    }

    func testFileRoundTrip() {
        let loc = ItemLocation.file(serverID: serverID, path: "/srv/www/index.html")
        XCTAssertEqual(ItemLocation.decode(loc.identifier), loc)
    }

    func testFilePathWithColonRoundTrips() {
        // Colons in paths are legal on unix and must survive decode.
        let loc = ItemLocation.file(serverID: serverID, path: "/archive/2026:q2/notes.txt")
        XCTAssertEqual(ItemLocation.decode(loc.identifier), loc)
    }

    func testFilePathNormalized() {
        let loc = ItemLocation.file(serverID: serverID, path: "srv//www///")
        // Normalized form is what should be encoded.
        XCTAssertEqual(loc.identifier.rawValue, "item:\(serverID.uuidString):/srv/www")
    }

    func testServerIDAccessor() {
        XCTAssertNil(ItemLocation.moorRoot.serverID)
        XCTAssertEqual(ItemLocation.serverRoot(serverID: serverID).serverID, serverID)
        XCTAssertEqual(ItemLocation.file(serverID: serverID, path: "/a").serverID, serverID)
    }

    func testRejectsGarbage() {
        XCTAssertNil(ItemLocation.decode(NSFileProviderItemIdentifier(rawValue: "gibberish")))
        XCTAssertNil(ItemLocation.decode(NSFileProviderItemIdentifier(rawValue: "server:not-a-uuid")))
        XCTAssertNil(ItemLocation.decode(NSFileProviderItemIdentifier(rawValue: "item:short")))
    }
}
