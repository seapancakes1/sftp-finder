import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

/// State for the "Set Minecraft folder…" sheet. Lets the user pin an
/// absolute remote path as the Minecraft install root, overriding Moor's
/// auto-detection (which only walks two levels deep).
@MainActor
final class ManualMCFolderModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case verifying
        case verified(detection: MinecraftDetection)
        case noSignals(path: String)
        case failed(message: String)
        case saved
    }

    @Published var path: String
    @Published var phase: Phase = .idle

    let connection: ServerConnection
    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let plugin: MoorMinecraftPlugin
    private var activeTask: Task<Void, Never>?

    init(
        connection: ServerConnection,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        plugin: MoorMinecraftPlugin = MoorMinecraftPlugin()
    ) {
        self.connection = connection
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.plugin = plugin

        // Prefill with cached detection path if present, else connection's default path.
        let cached = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        )
        self.path = cached?.rootPath ?? connection.defaultRemotePath ?? "/"
    }

    var canSave: Bool {
        switch phase {
        case .verified, .noSignals: return true
        default: return false
        }
    }

    // MARK: - Actions

    func verify() {
        let target = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        activeTask?.cancel()
        phase = .verifying
        activeTask = Task { [weak self] in
            await self?.runVerify(target: target)
        }
    }

    func save() {
        switch phase {
        case .verified(let detection):
            plugin.saveManualFolder(connection: connection, detection: detection)
            phase = .saved
        case .noSignals(let target):
            plugin.forceManualFolder(connection: connection, rootPath: target)
            phase = .saved
        default:
            return
        }
    }

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
    }

    // MARK: - Private

    private func runVerify(target: String) async {
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            defer { Task { await client.disconnect() } }
            let detection = try await plugin.verifyManualFolder(
                connection: connection,
                client: client,
                rootPath: target
            )
            if let detection {
                phase = .verified(detection: detection)
            } else {
                phase = .noSignals(path: target)
            }
        } catch is CancellationError {
            phase = .idle
        } catch {
            phase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }
}
