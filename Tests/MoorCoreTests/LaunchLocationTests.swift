import XCTest
@testable import MoorCore

final class LaunchLocationTests: XCTestCase {
    func test_writableFolderIsFine() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Moor-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertFalse(LaunchLocation.needsMove(folder))
    }

    func test_appOnAMountedDiskImageNeedsMove() throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("moor-ro-\(UUID().uuidString)")
        let source = work.appendingPathComponent("src/Moor.app/Contents")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let image = work.appendingPathComponent("ro.dmg").path
        let mount = work.appendingPathComponent("mnt").path
        guard hdiutil(["create", "-quiet", "-srcfolder", work.appendingPathComponent("src").path,
                       "-volname", "MoorTest", "-format", "UDZO", image]),
              hdiutil(["attach", "-quiet", "-nobrowse", "-readonly", "-mountpoint", mount, image]) else {
            throw XCTSkip("hdiutil isn't available here")
        }
        defer { _ = hdiutil(["detach", "-quiet", "-force", mount]) }
        XCTAssertTrue(LaunchLocation.needsMove(URL(fileURLWithPath: mount).appendingPathComponent("Moor.app")))
    }

    private func hdiutil(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    func test_translocatedCopyNeedsMove() {
        let url = URL(fileURLWithPath: "/private/var/folders/xy/abc/T/AppTranslocation/1234-5678/d/Moor.app")
        XCTAssertTrue(LaunchLocation.needsMove(url))
    }
}
