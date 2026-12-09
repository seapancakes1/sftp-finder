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
    private var trimmedRemotePath: String { defaultRemotePath.trimmingCharacters(in: .whitespacesAndNewlines) }
    @Published var finderPresentation: FinderPresentation = .umbrella

    @Published var authKind: AuthKind = .password
    @Published var password: String = ""
    @Published var privateKeyURL: URL?
    @Published var passphrase: String = ""
    /// The key itself, read when the user picks the file. Finder's
    /// extension is sandboxed and can't open the file by path, so the
    /// key's contents are what gets saved (in the Keychain).
    @Published private(set) var privateKeyPEM: String?
    @Published var keyImportError: String?

    /// Shown in the passphrase field when editing a connection that has
    /// one saved; leaving it untouched keeps the saved passphrase.
    static let storedSecretPlaceholder = "••••••"

    /// Saved secrets of the connection being edited, so Test Connection
    /// works without retyping them.
    private var storedPassword: String?
    private var storedKeyPEM: String?
    private var storedPassphrase: String?

    @Published var testState: TestState = .idle
    @Published var hostKeyMismatch: HostKeyMismatchError?
    private let knownHosts = KnownHostStore()

    /// Stable across Test Connection and Save so the known-host fingerprint we
    /// trust during test is the same one the saved connection will verify
    /// against. Reuses the existing ID on edit, otherwise preallocates.
    let connectionID: UUID
    var existingID: UUID? { /* nil when creating new */ return self.isEditingExisting ? connectionID : nil }
    private let isEditingExisting: Bool

    init(existing: ServerConnection? = nil, vault: CredentialVault = CredentialVault()) {
        self.connectionID = existing?.id ?? UUID()
        self.isEditingExisting = (existing != nil)
        guard let existing else { return }
        storedPassword = try? vault.password(for: existing.id)
        storedKeyPEM = (try? vault.privateKeyMaterial(for: existing.id)) ?? nil
        storedPassphrase = (try? vault.passphrase(for: existing.id)) ?? nil
        nickname = existing.nickname
        networkProtocol = existing.networkProtocol
        host = existing.host
        portText = String(existing.port)
        username = existing.username
        defaultRemotePath = existing.defaultRemotePath ?? ""
        finderPresentation = existing.finderPresentation
        switch existing.authentication {
        case .password:
            authKind = .password
        case .privateKey(let url, let passphraseRef):
            authKind = .privateKey
            privateKeyURL = url
            if passphraseRef != nil { passphrase = Self.storedSecretPlaceholder }
        }
    }

    func apply(parsed: ParsedConnectionURL) {
        networkProtocol = parsed.networkProtocol
        host = parsed.host
        portText = String(parsed.port)
        if let user = parsed.username { username = user }
        if let path = parsed.path { defaultRemotePath = path }
    }

    /// Called when the protocol picker changes. If the current port matches
    /// any protocol's default, update it to the new protocol's default —
    /// otherwise leave the user's custom value alone.
    func syncDefaultPortOnProtocolChange() {
        let knownDefaults = NetworkProtocol.allCases.map { $0.defaultPort }
        if let p = Int(portText), knownDefaults.contains(p) {
            portText = String(networkProtocol.defaultPort)
        }
    }

    var resolvedPort: Int {
        Int(portText).flatMap { $0 > 0 && $0 < 65536 ? $0 : nil } ?? networkProtocol.defaultPort
    }

    var isComplete: Bool {
        !nickname.trimmingCharacters(in: .whitespaces).isEmpty &&
        !host.trimmingCharacters(in: .whitespaces).isEmpty &&
        !username.trimmingCharacters(in: .whitespaces).isEmpty &&
        (authKind == .password ? (!password.isEmpty || storedPassword != nil) : hasKey)
    }

    /// A key was picked in this session or is already saved.
    var hasKey: Bool { privateKeyPEM != nil || storedKeyPEM != nil }

    /// Saved key-based connections from before keys were kept in the
    /// Keychain only have a path, which Finder can't use.
    var needsKeyReimport: Bool { authKind == .privateKey && !hasKey }

    /// Reads the key the user picked. The file importer's access to it
    /// ends with this call, so the contents are kept, not the URL.
    func importKey(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 64 * 1024,
                  let text = String(data: data, encoding: .utf8),
                  text.contains("PRIVATE KEY") else {
                keyImportError = "That isn't a private key file. Choose the key itself (for example id_ed25519), not the .pub file."
                return
            }
            privateKeyURL = url
            privateKeyPEM = text
            keyImportError = nil
        } catch {
            keyImportError = "Couldn't read \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// The passphrase to save: nil when unchanged from the saved one or empty.
    var newPassphrase: String? {
        guard authKind == .privateKey, !passphrase.isEmpty, passphrase != Self.storedSecretPlaceholder else { return nil }
        return passphrase
    }

    func buildConnection() -> ServerConnection {
        let auth: AuthenticationMethod
        switch authKind {
        case .password:
            auth = .password(keychainReference: connectionID.uuidString)
        case .privateKey:
            let url = privateKeyURL ?? URL(fileURLWithPath: "/dev/null")
            auth = .privateKey(
                path: url,
                passphraseKeychainReference: passphrase.isEmpty ? nil : connectionID.uuidString
            )
        }
        return ServerConnection(
            id: connectionID,
            nickname: nickname.trimmingCharacters(in: .whitespaces),
            networkProtocol: networkProtocol,
            host: host.trimmingCharacters(in: .whitespaces),
            port: resolvedPort,
            username: username.trimmingCharacters(in: .whitespaces),
            authentication: auth,
            defaultRemotePath: trimmedRemotePath.isEmpty ? nil : trimmedRemotePath,
            finderPresentation: finderPresentation
        )
    }

    func resolvedCredentials() -> ResolvedCredentials {
        switch authKind {
        case .password:
            return .password(password.isEmpty ? (storedPassword ?? "") : password)
        case .privateKey:
            let phrase: String?
            if passphrase == Self.storedSecretPlaceholder {
                phrase = storedPassphrase
            } else {
                phrase = passphrase.isEmpty ? nil : passphrase
            }
            if let pem = privateKeyPEM ?? storedKeyPEM {
                return .privateKeyMaterial(pem: pem, passphrase: phrase)
            }
            return .privateKey(keyPath: privateKeyURL ?? URL(fileURLWithPath: "/dev/null"), passphrase: phrase)
        }
    }

    func testConnection() async {
        testState = .testing
        do {
            let probe = ServerConnection(
                id: connectionID,
                nickname: nickname,
                networkProtocol: networkProtocol,
                host: host.trimmingCharacters(in: .whitespaces),
                port: resolvedPort,
                username: username.trimmingCharacters(in: .whitespaces),
                authentication: .password(keychainReference: connectionID.uuidString),
                defaultRemotePath: nil
            )
            let result = try await RemoteFileClientFactory.testConnection(
                connection: probe,
                credentials: resolvedCredentials(),
                knownHosts: knownHosts
            )
            let fp = result.fingerprint?.display ?? "Connected (no fingerprint)"
            testState = .success(fingerprint: fp)
        } catch let mismatch as HostKeyMismatchError {
            hostKeyMismatch = mismatch
            testState = .failure(message: "The server's identity changed. Review before trusting.")
        } catch {
            testState = .failure(message: HumanErrorFormatter.describe(error))
        }
    }

    /// Called when the user explicitly accepts a new (changed) host key during
    /// an Add/Edit flow. Forgets the old fingerprint and re-runs Test Connection
    /// so the new fingerprint is captured and persisted via TOFU.
    func acceptHostKeyChange() async {
        try? knownHosts.forget(connectionID: connectionID)
        hostKeyMismatch = nil
        await testConnection()
    }
}
