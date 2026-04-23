import XCTest
@testable import MoorMinecraft

final class MinecraftDetectionSchemaTests: XCTestCase {

    func test_freshWrites_useCurrentSchemaVersion() {
        let detection = MinecraftDetection(
            connectionID: UUID(),
            detectedAt: Date(),
            engine: .neoforge,
            existingFolders: [.mods, .config],
            rootPath: "/mc"
        )
        XCTAssertEqual(detection.schemaVersion, MinecraftDetection.currentSchemaVersion)
    }

    func test_oldCachedBlobWithoutSchemaVersion_decodesAsVersion1() throws {
        // Emulate a pre-M6 cached blob: no `schemaVersion` key at all.
        // Must still decode, with schemaVersion defaulted to 1 so the
        // boot sweep recognizes it as stale.
        let json = """
        {
          "connectionID": "\(UUID().uuidString)",
          "detectedAt": 0,
          "engine": "forge",
          "existingFolders": ["mods", "config"],
          "rootPath": "/mc",
          "manuallySet": false
        }
        """
        let data = Data(json.utf8)
        let decoded = try JSONDecoder().decode(MinecraftDetection.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.engine, .forge)
        XCTAssertLessThan(decoded.schemaVersion, MinecraftDetection.currentSchemaVersion)
    }

    func test_roundTrip_preservesSchemaVersion() throws {
        let original = MinecraftDetection(
            connectionID: UUID(),
            detectedAt: Date(timeIntervalSince1970: 100),
            engine: .fabric,
            existingFolders: [.mods],
            rootPath: "/mc",
            minecraftVersion: "1.20.1",
            loaderVersion: "0.15.0",
            schemaVersion: 2
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MinecraftDetection.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, 2)
        XCTAssertEqual(decoded.minecraftVersion, "1.20.1")
        XCTAssertEqual(decoded.loaderVersion, "0.15.0")
    }

    func test_explicitlyWrittenSchemaVersion_roundTrips() throws {
        // Future-proofing: when we bump to v3 later, blobs written at v2
        // should still carry v2 through a decode. Avoids silent up-rev
        // on read — the boot sweep looks at the stored value.
        let original = MinecraftDetection(
            connectionID: UUID(),
            detectedAt: Date(timeIntervalSince1970: 0),
            engine: nil,
            existingFolders: [],
            rootPath: "/",
            schemaVersion: 2
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MinecraftDetection.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, 2)
    }
}
