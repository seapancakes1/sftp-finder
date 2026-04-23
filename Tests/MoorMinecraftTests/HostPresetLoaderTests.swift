import XCTest
@testable import MoorMinecraft
@testable import MoorCore

final class HostPresetLoaderTests: XCTestCase {
    func testBundledJSONDecodes() throws {
        // Loads the real bundled resource through the normal code path.
        let presets = try HostPresetLoader.load()
        XCTAssertFalse(presets.isEmpty, "Expected at least one bundled preset")
        for preset in presets {
            XCTAssertEqual(preset.providerID, MoorMinecraftPlugin.pluginID)
            XCTAssertFalse(preset.id.isEmpty)
            XCTAssertFalse(preset.name.isEmpty)
            XCTAssertFalse(preset.category.isEmpty)
            XCTAssertFalse(preset.credentialHelpText.isEmpty)
            XCTAssertGreaterThan(preset.defaultPort, 0)
            XCTAssertLessThan(preset.defaultPort, 65536)
        }
    }

    func testDecodesWellFormedJSON() throws {
        let json = """
        [
          {
            "id": "test",
            "category": "Test Category",
            "name": "Test Host",
            "defaultProtocol": "sftp",
            "defaultPort": 2022,
            "defaultRemotePath": "/home",
            "credentialHelpText": "help",
            "credentialHelpURL": "https://example.com",
            "iconSystemName": "server.rack",
            "verified": true
          }
        ]
        """.data(using: .utf8)!
        let presets = try HostPresetLoader.decode(data: json)
        XCTAssertEqual(presets.count, 1)
        XCTAssertEqual(presets[0].id, "test")
        XCTAssertEqual(presets[0].defaultProtocol, .sftp)
        XCTAssertEqual(presets[0].defaultPort, 2022)
        XCTAssertEqual(presets[0].defaultRemotePath, "/home")
        XCTAssertEqual(presets[0].credentialHelpURL, URL(string: "https://example.com"))
        XCTAssertTrue(presets[0].verified)
    }

    func testDecodesNullableFields() throws {
        let json = """
        [
          {
            "id": "nullish",
            "category": "Test",
            "name": "Test",
            "defaultProtocol": "ftp",
            "defaultPort": 21,
            "defaultRemotePath": null,
            "credentialHelpText": "help",
            "credentialHelpURL": null,
            "iconSystemName": "server.rack",
            "verified": false
          }
        ]
        """.data(using: .utf8)!
        let presets = try HostPresetLoader.decode(data: json)
        XCTAssertNil(presets[0].defaultRemotePath)
        XCTAssertNil(presets[0].credentialHelpURL)
        XCTAssertFalse(presets[0].verified)
    }

    func testThrowsOnUnknownProtocol() {
        let json = """
        [
          {
            "id": "bad",
            "category": "Test",
            "name": "Bad",
            "defaultProtocol": "gopher",
            "defaultPort": 70,
            "credentialHelpText": "help",
            "iconSystemName": "server.rack",
            "verified": false
          }
        ]
        """.data(using: .utf8)!
        XCTAssertThrowsError(try HostPresetLoader.decode(data: json)) { err in
            XCTAssertEqual(err as? HostPresetLoaderError, .decodeFailed)
        }
    }

    func testThrowsOnMalformedJSON() {
        let json = "{ not valid json".data(using: .utf8)!
        XCTAssertThrowsError(try HostPresetLoader.decode(data: json)) { err in
            XCTAssertEqual(err as? HostPresetLoaderError, .decodeFailed)
        }
    }

    func testEmptyArrayDecodesToEmpty() throws {
        let json = "[]".data(using: .utf8)!
        let presets = try HostPresetLoader.decode(data: json)
        XCTAssertTrue(presets.isEmpty)
    }
}
