import Foundation
import MoorCore

@MainActor
final class ConnectionFormModel: ObservableObject {
    enum AuthKind: String, CaseIterable, Identifiable {
        case password
        case privateKey
        var id: String { rawValue }
        var label: String {
            switch self {
            case .password: return "Password"
            case .privateKey: return "SSH Private Key"
            }
        }
    }

    enum TestState: Equatable {
        case idle
        case testing
        case success(fingerprint: String)
        case failure(message: String)
    }

    @Published var nickname: String = ""
    @Published var networkProtocol: NetworkProtocol = .sftp
    @Published var host: String = ""
    @Published var portText: String = "22"
    @Published var username: String = ""
    @Published var defaultRemotePath: String = ""

    @Published var authKind: AuthKind = .password
    @Published var password: String = ""
    @Published var privateKeyURL: URL?
    @Published var passphrase: String = ""

    @Published var testState: TestState = .idle

    let existingID: UUID?

    init(existing: ServerConnection? = nil) {
        self.existingID = existing?.id
        guard let existing else { return }
        nickname = existing.nickname
        networkProtocol = existing.networkProtocol
        host = existing.host
        portText = String(existing.port)
        username = existing.username
        defaultRemotePath = existing.defaultRemotePath ?? ""
        switch existing.authentication {
        case .password:
            authKind = .password
        case .privateKey(let url, let passphraseRef):
            authKind = .privateKey
            privateKeyURL = url
            if passphraseRef != nil { passphrase = "••••••" }
        }
    }

    func apply(parsed: ParsedConnectionURL) {
        networkProtocol = parsed.networkProtocol
        host = parsed.host
        portText = String(parsed.port)
        if let user = parsed.username { username = user }
        if let path = parsed.path { defaultRemotePath = path }
    }

    var resolvedPort: Int {
        Int(portText).flatMap { $0 > 0 && $0 < 65536 ? $0 : nil } ?? networkProtocol.defaultPort
    }

    var isComplete: Bool {
        !nickname.trimmingCharacters(in: .whitespaces).isEmpty &&
        !host.trimmingCharacters(in: .whitespaces).isEmpty &&
        !username.trimmingCharacters(in: .whitespaces).isEmpty &&
        (authKind == .password ? !password.isEmpty : privateKeyURL != nil)
    }

    func buildConnection() -> ServerConnection {
        let auth: AuthenticationMethod
        switch authKind {
        case .password:
            auth = .password(keychainReference: (existingID ?? UUID()).uuidString)
        case .privateKey:
            let url = privateKeyURL ?? URL(fileURLWithPath: "/dev/null")
            auth = .privateKey(
                path: url,
                passphraseKeychainReference: passphrase.isEmpty ? nil : (existingID ?? UUID()).uuidString
            )
        }
        return ServerConnection(
            id: existingID ?? UUID(),
            nickname: nickname.trimmingCharacters(in: .whitespaces),
            networkProtocol: networkProtocol,
            host: host.trimmingCharacters(in: .whitespaces),
            port: resolvedPort,
            username: username.trimmingCharacters(in: .whitespaces),
            authentication: auth,
            defaultRemotePath: defaultRemotePath.isEmpty ? nil : defaultRemotePath
        )
    }

    func resolvedCredentials() -> ResolvedCredentials {
        switch authKind {
        case .password:
            return .password(password)
        case .privateKey:
            return .privateKey(keyPath: privateKeyURL ?? URL(fileURLWithPath: "/dev/null"),
                               passphrase: passphrase.isEmpty ? nil : passphrase)
        }
    }

    func testConnection() async {
        testState = .testing
        guard networkProtocol == .sftp else {
            testState = .failure(message: "FTP/FTPS testing isn't implemented yet — Phase 2 ships SFTP only.")
            return
        }
        do {
            let result = try await SFTPClientCitadel.testConnection(
                host: host.trimmingCharacters(in: .whitespaces),
                port: resolvedPort,
                username: username.trimmingCharacters(in: .whitespaces),
                credentials: resolvedCredentials()
            )
            let fp = result.fingerprint?.display ?? "Connected (no fingerprint)"
            testState = .success(fingerprint: fp)
        } catch {
            testState = .failure(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }
}
