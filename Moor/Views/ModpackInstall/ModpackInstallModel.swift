import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

@MainActor
final class ModpackInstallModel: ObservableObject {
    enum Phase {
        case reading
        case readFailed(message: String)
        case preview(index: ModrinthIndex, overrideCount: Int, installCount: Int, skipCount: Int)
        case installing(progress: ModpackInstaller.Progress)
        case done(summary: SummaryDisplay)
        case failed(message: String)
    }

    /// Flattened summary the sheet can read without having to import
    /// `ModpackInstaller.Summary` (which is nested inside an actor).
    struct SummaryDisplay: Equatable {
        let installed: Int
        let skippedClientOnly: Int
        let overridesCopied: Int
        let failures: [FailureRow]

        struct FailureRow: Equatable, Identifiable {
            let id: UUID = UUID()
            let path: String
            let reason: String
        }
    }

    @Published var phase: Phase = .reading

    let connection: ServerConnection
    let mrpackURL: URL

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let installer: ModpackInstaller
    private let reader: MRPackReader
    private var activeTask: Task<Void, Never>?

    init(
        connection: ServerConnection,
        mrpackURL: URL,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        installer: ModpackInstaller = ModpackInstaller(),
        reader: MRPackReader = MRPackReader()
    ) {
        self.connection = connection
        self.mrpackURL = mrpackURL
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.installer = installer
        self.reader = reader
    }

    // MARK: - Lifecycle

    func start() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.readIndex()
        }
    }

    func confirmInstall() {
        guard case .preview(let index, _, _, _) = phase else { return }
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.runInstall(index: index)
        }
    }

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
    }

    // MARK: - Phases

    private func readIndex() async {
        phase = .reading
        do {
            let index = try reader.readIndex(from: mrpackURL)
            let overrides = (try? reader.listOverrides(from: mrpackURL)) ?? []
            let installCount = index.files.filter(\.shouldInstallOnServer).count
            let skipCount = index.files.count - installCount
            phase = .preview(
                index: index,
                overrideCount: overrides.count,
                installCount: installCount,
                skipCount: skipCount
            )
        } catch let err as MRPackError {
            phase = .readFailed(message: Self.describe(err))
        } catch {
            phase = .readFailed(message: HumanErrorFormatter.describe(error))
        }
    }

    private func runInstall(index: ModrinthIndex) async {
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            let rootPath = connection.defaultRemotePath.map { $0.isEmpty ? "/" : $0 } ?? "/"

            phase = .installing(progress: ModpackInstaller.Progress(
                phase: .preparing, filesDone: 0, filesTotal: 0, currentFile: nil
            ))

            let summary = await installer.install(
                index: index,
                mrpackURL: mrpackURL,
                client: client,
                rootPath: rootPath,
                concurrency: 4,
                progress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.phase = .installing(progress: progress)
                    }
                }
            )

            await client.disconnect()
            await domains.signalServerRefresh(for: connection.id)

            phase = .done(summary: SummaryDisplay(
                installed: summary.installed,
                skippedClientOnly: summary.skippedClientOnly,
                overridesCopied: summary.overridesCopied,
                failures: summary.failures.map {
                    SummaryDisplay.FailureRow(path: $0.path, reason: reasonString(for: $0))
                }
            ))
        } catch {
            phase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }

    private func reasonString(for outcome: ModpackInstaller.Outcome) -> String {
        if case .failed(let reason) = outcome.status { return reason }
        return "unknown"
    }

    private static func describe(_ error: MRPackError) -> String {
        switch error {
        case .unsafePath(let p): return "Unsafe path in manifest: \(p)"
        case .indexMissing: return "modrinth.index.json missing from the .mrpack"
        case .readFailed(let m): return "Couldn't read .mrpack: \(m)"
        case .missingDownloadURL(let p): return "No download URL for \(p)"
        case .hashMismatch(let p): return "Hash mismatch for \(p)"
        case .downloadFailed(let p, let m): return "Download failed for \(p): \(m)"
        case .unsupportedFormatVersion(let v): return "Unsupported formatVersion \(v)"
        case .unsupportedGame(let g): return "Unsupported game \"\(g)\""
        }
    }
}
