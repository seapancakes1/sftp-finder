import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

@MainActor
final class DeleteRemoteFolderModel: ObservableObject {
    enum Phase: Equatable {
        case scanning
        case ready(fileCount: Int, totalBytes: Int64)
        case scanFailed(message: String)
        case working(StepProgress)
        case finished(backupURL: URL?)
        case failed(message: String)
    }

    struct StepProgress: Equatable {
        let description: String
        let fraction: Double?
    }

    // MARK: Inputs

    let connection: ServerConnection
    let path: String
    let humanName: String
    let reason: String
    let requiresTypedConfirmation: Bool

    // MARK: Outputs

    @Published var phase: Phase = .scanning
    @Published var backupFirst: Bool
    @Published var confirmationText: String = ""

    // MARK: Dependencies

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private var activeTask: Task<Void, Never>?

    init(
        connection: ServerConnection,
        path: String,
        humanName: String,
        reason: String,
        requiresTypedConfirmation: Bool,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager
    ) {
        self.connection = connection
        self.path = path
        self.humanName = humanName
        self.reason = reason
        self.requiresTypedConfirmation = requiresTypedConfirmation
        self.backupFirst = true
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
    }

    // MARK: - Computed

    var expectedConfirmation: String {
        "delete \(humanName.lowercased())"
    }

    var confirmationMatches: Bool {
        confirmationText.trimmingCharacters(in: .whitespaces).lowercased() == expectedConfirmation
    }

    var canDelete: Bool {
        guard case .ready = phase else { return false }
        if requiresTypedConfirmation { return confirmationMatches }
        return true
    }

    // MARK: - Scan

    func startScan() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.scan()
        }
    }

    private func scan() async {
        phase = .scanning
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            let stats = try await RemoteFolderWalker().stats(client: client, startPath: path)
            await client.disconnect()
            phase = .ready(fileCount: stats.fileCount, totalBytes: stats.totalBytes)
        } catch is CancellationError {
            // Leaving the sheet cancels the scan; phase stays whatever it was.
        } catch {
            phase = .scanFailed(message: HumanErrorFormatter.describe(error))
        }
    }

    // MARK: - Delete

    func commitDelete() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.performDelete()
        }
    }

    private func performDelete() async {
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()

            var backupURL: URL?
            if backupFirst {
                let destination = RemoteFolderBackup.suggestedDestinationURL(
                    nickname: connection.nickname,
                    folderPath: path
                )
                try await RemoteFolderBackup().backup(
                    client: client,
                    folderPath: path,
                    destination: destination,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.applyBackupProgress(progress, destination: destination)
                        }
                    }
                )
                backupURL = destination
            }

            phase = .working(StepProgress(description: "Deleting \(humanName) on server…", fraction: nil))
            try await client.removeRecursively(at: path)
            await client.disconnect()

            // Finder cache needs nudging — the file was just removed.
            await domains.signalServerRefresh(for: connection.id)

            phase = .finished(backupURL: backupURL)
        } catch is CancellationError {
            phase = .failed(message: "Cancelled.")
        } catch {
            phase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }

    private func applyBackupProgress(_ progress: RemoteFolderBackup.Progress, destination: URL) {
        let description: String
        var fraction: Double? = nil
        switch progress.phase {
        case .scanning:
            description = "Preparing to back up \(humanName)…"
        case .downloading:
            if progress.filesTotal > 0 {
                description = "Backing up to Downloads (\(progress.filesDone) of \(progress.filesTotal) files)…"
                fraction = Double(progress.filesDone) / Double(progress.filesTotal) * 0.9
            } else {
                description = "Backing up to Downloads…"
            }
        case .zipping:
            description = "Saving backup…"
            fraction = 0.95
        case .done:
            description = "Backup saved: \(destination.lastPathComponent)"
            fraction = 1.0
        }
        phase = .working(StepProgress(description: description, fraction: fraction))
    }

    // MARK: - Cancellation

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
    }
}
