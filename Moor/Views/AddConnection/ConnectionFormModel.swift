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
    @Published var hostKeyMismatch: HostKeyMismatchError?
    private let knownHosts = KnownHostStore()

    /// Inline credential-help strip shown under the Authentication section when
    /// a preset contributes guidance (e.g. "your SFTP password is the same as
    /// your panel password"). `nil` when the user hasn't applied a preset.
    @Published var credentialHelpText: String?
    @Published var credentialHelpURL: URL?
    /// Name of the last applied preset, surfaced in the help strip as
    /// attribution. Not used to gate any logic.
    @Published var appliedPresetName: String?

    /// Stable across Test Connection and Save so the known-host fingerprint we
    /// trust during test is the same one the saved connection will verify
    /// against. Reuses the existing ID on edit, otherwise preallocates.
    let connectionID: UUID
    var existingID: UUID? { /* nil when creating new */ return self.isEditingExisting ? connectionID : nil }
    private let isEditingExisting: Bool

    init(existing: ServerConnection? = nil) {
        self.connectionID = existing?.id ?? UUID()
        self.isEditingExisting = (existing != nil)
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

    /// Applies a preset's non-secret defaults to the form. Leaves nickname,
    /// host, username, and credentials alone — those are user-specific.
    func apply(preset: ConnectionPreset) {
        networkProtocol = preset.defaultProtocol
        portText = String(preset.defaultPort)
        if let path = preset.defaultRemotePath { defaultRemotePath = path }
        credentialHelpText = preset.credentialHelpText
        credentialHelpURL = preset.credentialHelpURL
        appliedPresetName = preset.name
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
        (authKind == .password ? !password.isEmpty : privateKeyURL != nil)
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
