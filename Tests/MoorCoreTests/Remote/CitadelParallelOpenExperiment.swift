import XCTest
import Foundation
@preconcurrency import Citadel
import NIOCore
import Crypto
@testable import MoorCore

/// Experiment, not a regression test. v1's ScanModsModel documents a
/// precondition failure inside NIOSSH's child-channel state machine when
/// several files are opened in parallel on ONE Citadel `SFTPClient`. This
/// drives a raw Citadel client (no Moor code in the I/O path) through
/// parallel opens, parallel reads on one handle and parallel uploads, and
/// also probes Citadel's `listDirectory` handle leak (it never sends
/// SSH_FXP_CLOSE for the directory handle).
///
/// Result (2026-12-08, Citadel 0.12.1, swift-nio-ssh fork 0.3.8, swift-nio
/// 2.105.3, OpenSSH on macOS): no crash in any scenario, including tearing
/// the channel down with many reads in flight. The v1 precondition was most
/// likely the fork bug fixed in 0.3.7 (a937613), which R0's 0.3.8 floor
/// includes. Concurrent requests on one SFTP channel are safe, which is
/// what SFTPSession's read and write pipelining relies on. The
/// listDirectory probe confirmed one leaked server descriptor per listing
/// (1,200 after 1,200 listings).
///
/// Disabled by default because a reproduction would crash the whole test
/// process. Run it on its own with
/// `TEST_RUNNER_MOOR_RUN_CITADEL_EXPERIMENT=1` plus the
/// `TEST_RUNNER_MOOR_TEST_SFTP_*` variables and
/// `-only-testing:MoorCoreTests/CitadelParallelOpenExperiment`.
final class CitadelParallelOpenExperiment: XCTestCase {
    private func gate() throws -> SFTPTestEnvironment {
        guard ProcessInfo.processInfo.environment["MOOR_RUN_CITADEL_EXPERIMENT"] == "1" else {
            throw XCTSkip("Citadel experiment disabled; set TEST_RUNNER_MOOR_RUN_CITADEL_EXPERIMENT=1 to run")
        }
        return try SFTPTestEnvironment.load()
    }

    private func connectRaw(_ env: SFTPTestEnvironment) async throws -> (SSHClient, Citadel.SFTPClient) {
        let key = try Curve25519.Signing.PrivateKey(sshEd25519: try env.keyPEM)
        let auth = SSHAuthenticationMethod.ed25519(username: env.user, privateKey: key)
        let settings = SSHClientSettings(
            host: env.host,
            port: env.port,
            authenticationMethod: { auth },
            hostKeyValidator: .acceptAnything()
        )
        let ssh = try await SSHClient.connect(to: settings)
        let sftp = try await ssh.openSFTP()
        return (ssh, sftp)
    }

    func testParallelOpensOnOneSFTPClient() async throws {
        let env = try gate()
        let (ssh, sftp) = try await connectRaw(env)
        let dir = env.makeScratchPath()
        try await sftp.createDirectory(atPath: dir)

        let fileCount = 32
        let fileSize = 256 * 1024
        var payload = ByteBuffer()
        payload.writeBytes((0..<fileSize).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        for i in 0..<fileCount {
            let buffer = payload
            try await sftp.withFile(filePath: "\(dir)/f\(i)", flags: [.write, .create, .truncate]) { file in
                try await file.write(buffer, at: 0)
            }
        }
        print("EXPERIMENT: wrote \(fileCount) files sequentially")

        // 1. Parallel opens + chunked reads, 5 rounds.
        for round in 0..<5 {
            let total = try await withThrowingTaskGroup(of: Int.self) { group in
                for i in 0..<fileCount {
                    group.addTask {
                        try await sftp.withFile(filePath: "\(dir)/f\(i)", flags: .read) { file in
                            var offset: UInt64 = 0
                            while true {
                                let chunk = try await file.read(from: offset, length: 64 * 1024)
                                if chunk.readableBytes == 0 { break }
                                offset += UInt64(chunk.readableBytes)
                            }
                            return Int(offset)
                        }
                    }
                }
                return try await group.reduce(0, +)
            }
            XCTAssertEqual(total, fileCount * fileSize)
            print("EXPERIMENT: parallel-open round \(round) ok (\(total) bytes)")
        }

        // 2. Many outstanding reads on ONE handle (read pipelining).
        let pipelined = try await sftp.withFile(filePath: "\(dir)/f0", flags: .read) { file in
            try await withThrowingTaskGroup(of: Int.self) { group in
                for i in 0..<16 {
                    group.addTask {
                        let chunk = try await file.read(from: UInt64(i * 16 * 1024), length: 16 * 1024)
                        return chunk.readableBytes
                    }
                }
                return try await group.reduce(0, +)
            }
        }
        XCTAssertEqual(pipelined, fileSize)
        print("EXPERIMENT: 16 outstanding reads on one handle ok")

        // 3. Parallel uploads (each write is sliced to 32,000-byte requests).
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<16 {
                let buffer = payload
                group.addTask {
                    try await sftp.withFile(filePath: "\(dir)/u\(i)", flags: [.write, .create, .truncate]) { file in
                        try await file.write(buffer, at: 0)
                    }
                }
            }
            try await group.waitForAll()
        }
        print("EXPERIMENT: 16 parallel uploads ok")

        // 4. Parallel listDirectory + stat mix.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<32 {
                group.addTask {
                    if i % 2 == 0 {
                        _ = try await sftp.listDirectory(atPath: dir)
                    } else {
                        _ = try await sftp.getAttributes(at: "\(dir)/f\(i)")
                    }
                }
            }
            try await group.waitForAll()
        }
        print("EXPERIMENT: parallel list/stat mix ok")

        // 5. Tear the SFTP channel down while many reads are in flight. This
        //    is the "stream torn down mid-transfer" case fixed in the
        //    swift-nio-ssh fork's 0.3.7 (a937613: window adjust sent after a
        //    locally-initiated close trapped in sendChannelWindowAdjust).
        let (ssh2, sftp2) = try await connectRaw(env)
        let streams = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for i in 0..<fileCount {
                    group.addTask {
                        _ = try? await sftp2.withFile(filePath: "\(dir)/f\(i)", flags: .read) { file in
                            for _ in 0..<64 {
                                _ = try await file.read(from: 0, length: 64 * 1024)
                            }
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        try? await sftp2.close()
        _ = try? await streams.value
        try? await ssh2.close()
        print("EXPERIMENT: closed SFTP channel mid-transfer without a trap")

        // Cleanup.
        for i in 0..<fileCount { try? await sftp.remove(at: "\(dir)/f\(i)") }
        for i in 0..<16 { try? await sftp.remove(at: "\(dir)/u\(i)") }
        try? await sftp.rmdir(at: dir)
        try? await sftp.close()
        try? await ssh.close()
    }

    /// Citadel's `listDirectory` opens a directory handle and never closes
    /// it. sftp-server keeps one fd per open handle, so a long-lived session
    /// eventually hits the server process's fd limit.
    func testListDirectoryHandleLeak() async throws {
        let env = try gate()
        let (ssh, sftp) = try await connectRaw(env)
        let dir = env.makeScratchPath()
        try await sftp.createDirectory(atPath: dir)
        var failedAt: Int?
        var failure: String?
        for i in 1...1200 {
            do {
                _ = try await sftp.listDirectory(atPath: dir)
            } catch {
                failedAt = i
                failure = String(reflecting: error)
                break
            }
        }
        print("EXPERIMENT: listDirectory leak probe failedAt=\(failedAt.map(String.init) ?? "never") error=\(failure ?? "-")")
        // Count the directory handles sftp-server still holds for this dir.
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-nP", "-c", "sftp-serv", "-Fn"]
        let pipe = Pipe()
        lsof.standardOutput = pipe
        lsof.standardError = FileHandle.nullDevice
        try lsof.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        lsof.waitUntilExit()
        let dirName = (dir as NSString).lastPathComponent
        let openHandles = out.split(separator: "\n").filter { $0.hasPrefix("n") && $0.contains(dirName) }.count
        print("EXPERIMENT: sftp-server fds open on the listed dir after 1200 lists: \(openHandles)")
        // A fresh session must work again.
        try? await sftp.close()
        try? await ssh.close()
        let (ssh2, sftp2) = try await connectRaw(env)
        try await sftp2.rmdir(at: dir)
        try? await sftp2.close()
        try? await ssh2.close()
    }
}
