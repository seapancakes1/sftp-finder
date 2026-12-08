import XCTest
@testable import MoorCore

final class RemoteFileClientFactoryTests: XCTestCase {
    func testSFTPRunsOnSessionPool() throws {
        let conn = ServerConnection(
            nickname: "test",
            networkProtocol: .sftp,
            host: "example.com",
            port: 22,
            username: "user",
            authentication: .password(keychainReference: "x")
        )
        let client = try RemoteFileClientFactory.make(
            connection: conn,
            credentials: .password("p")
        )
        let adapter = try XCTUnwrap(client as? RemoteFileSystemClient)
        XCTAssertTrue(adapter.fileSystem is RemoteSessionPool)
    }

    func testFTPRunsOnFTPFileSystemWithNoTLS() throws {
        let conn = ServerConnection(
            nickname: "test",
            networkProtocol: .ftp,
            host: "example.com",
            port: 21,
            username: "user",
            authentication: .password(keychainReference: "x")
        )
        let client = try RemoteFileClientFactory.make(
            connection: conn,
            credentials: .password("p")
        )
        let adapter = try XCTUnwrap(client as? RemoteFileSystemClient)
        XCTAssertTrue(adapter.fileSystem is FTPFileSystem)
        XCTAssertEqual(RemoteFileClientFactory.tlsMode(for: conn), .none)
    }

    func testFTPSOnPort990IsImplicit() {
        let conn = ServerConnection(
            nickname: "test",
            networkProtocol: .ftps,
            host: "example.com",
            port: 990,
            username: "user",
            authentication: .password(keychainReference: "x")
        )
        XCTAssertEqual(RemoteFileClientFactory.tlsMode(for: conn), .implicit)
    }

    func testFTPSOnPort21IsExplicit() {
        let conn = ServerConnection(
            nickname: "test",
            networkProtocol: .ftps,
            host: "example.com",
            port: 21,
            username: "user",
            authentication: .password(keychainReference: "x")
        )
        XCTAssertEqual(RemoteFileClientFactory.tlsMode(for: conn), .explicit)
    }

    func testFTPSOnCustomPortIsExplicit() {
        // Anything other than 990 defaults to explicit AUTH TLS.
        let conn = ServerConnection(
            nickname: "test",
            networkProtocol: .ftps,
            host: "example.com",
            port: 2121,
            username: "user",
            authentication: .password(keychainReference: "x")
        )
        XCTAssertEqual(RemoteFileClientFactory.tlsMode(for: conn), .explicit)
    }
}
