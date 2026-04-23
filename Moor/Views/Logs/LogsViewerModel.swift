import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

/// Drives the Logs sheet: latest-log tail fetch + crash-report list +
/// selected-report fetch. Non-intrusive by design — no background
/// polling. User explicitly triggers via Refresh button; first fetch
/// fires on sheet open.
@MainActor
final class LogsViewerModel: ObservableObject {
    /// Which pane the user has selected at the top of the sheet. M9
    /// ships with two; future additions (oncall channels, audit log)
    /// would extend this.
    enum Tab: String, CaseIterable, Identifiable {
        case latestLog
        case crashReports
        var id: String { rawValue }
        var label: String {
            switch self {
            case .latestLog: return "Latest log"
            case .crashReports: return "Crash reports"
            }
        }
    }

    enum LatestLogPhase: Equatable {
        case idle
        case loading
        case loaded(tail: LogFileFetcher.Tail, lines: [LogLine])
        case failed(message: String)
    }

    enum CrashPhase: Equatable {
        case idle
        case loading
        case loaded(reports: [CrashReportLister.Report])
        case failed(message: String)
    }

    enum CrashBodyPhase: Equatable {
        case idle
        case loading(path: String)
        case loaded(path: String, text: String)
        case failed(path: String, message: String)
    }

    // MARK: - Published

    @Published var tab: Tab = .latestLog
    @Published var latestLogPhase: LatestLogPhase = .idle
    @Published var crashPhase: CrashPhase = .idle
    @Published var crashBodyPhase: CrashBodyPhase = .idle
    @Published var selectedCrashID: String?

    /// Search text applied to the latest-log view. Filters by case-
    /// insensitive substring on the full raw line.
    @Published var searchText: String = ""
    /// Minimum severity filter. `nil` = show everything (including
    /// continuation lines). `.info` hides debug/trace; `.warn` shows
    /// only warn+, etc.
    @Published var levelFilter: LogLine.Level?

    // MARK: - Inputs

    let connection: ServerConnection

    // MARK: - Dependencies

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let fetcher: LogFileFetcher
    private let crashLister: CrashReportLister
    private var activeTask: Task<Void, Never>?

    init(
        connection: ServerConnection,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        fetcher: LogFileFetcher = LogFileFetcher(),
        crashLister: CrashReportLister = CrashReportLister()
    ) {
        self.connection = connection
        self.vault = vault
        self.knownHosts = knownHosts
        self.fetcher = fetcher
        self.crashLister = crashLister
    }

    // MARK: - Lifecycle

    /// Called once on sheet appear. Fires both the log tail fetch +
    /// the crash report listing so the user sees both tabs populated
    /// before they switch.
    func start() {
        refreshLatestLog()
        refreshCrashReports()
    }

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
    }

    // MARK: - Latest log

    func refreshLatestLog() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.performLatestLogFetch()
        }
    }

    private func performLatestLogFetch() async {
        latestLogPhase = .loading
        let detection = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        )
        guard let detection else {
            latestLogPhase = .failed(message: "No Minecraft detection on this connection.")
            return
        }
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            defer { Task { await client.disconnect() } }
            let logPath = Self.join("logs/latest.log", under: detection.rootPath)
            let tail = try await fetcher.fetchTail(path: logPath, client: client)
            let lines = LogParser.parse(tail.text)
            latestLogPhase = .loaded(tail: tail, lines: lines)
        } catch {
            latestLogPhase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }

    /// Post-filter the loaded lines according to `searchText` +
    /// `levelFilter`. Kept off the main render path so the view can
    /// call it from body without re-traversing on every keystroke.
    var filteredLines: [LogLine] {
        guard case .loaded(_, let lines) = latestLogPhase else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        let threshold = levelFilter?.severity
        return lines.filter { line in
            if let threshold {
                // Continuations attach to the previous entry — include
                // them when the previous entry matched the threshold.
                // Simpler rule (v1): keep them only when threshold is
                // <= info so errors with stack traces still show the
                // traces when the user filters to ERROR+.
                if line.level == nil {
                    // Include continuations when the user is viewing
                    // errors so stack traces stay attached.
                    if threshold >= LogLine.Level.warn.severity { return true }
                    return true
                }
                if let lvl = line.level, lvl.severity < threshold { return false }
            }
            if !query.isEmpty {
                return line.rawLine.lowercased().contains(query)
            }
            return true
        }
    }

    // MARK: - Crash reports

    func refreshCrashReports() {
        Task { [weak self] in
            await self?.performCrashListing()
        }
    }

    private func performCrashListing() async {
        crashPhase = .loading
        let detection = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        )
        guard let detection else {
            crashPhase = .failed(message: "No Minecraft detection on this connection.")
            return
        }
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            defer { Task { await client.disconnect() } }
            let reports = await crashLister.listReports(
                rootPath: detection.rootPath,
                client: client
            )
            crashPhase = .loaded(reports: reports)
            // Auto-select the newest crash so the user doesn't have to
            // click — they opened the sheet to see crashes.
            if selectedCrashID == nil, let first = reports.first {
                selectedCrashID = first.id
                await loadCrashBody(path: first.path)
            }
        } catch {
            crashPhase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }

    func selectCrash(_ report: CrashReportLister.Report) {
        selectedCrashID = report.id
        Task { [weak self] in
            await self?.loadCrashBody(path: report.path)
        }
    }

    private func loadCrashBody(path: String) async {
        crashBodyPhase = .loading(path: path)
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            defer { Task { await client.disconnect() } }
            let body = try await crashLister.fetchReport(path: path, client: client)
            crashBodyPhase = .loaded(path: path, text: body)
        } catch {
            crashBodyPhase = .failed(
                path: path,
                message: HumanErrorFormatter.describe(error)
            )
        }
    }

    // MARK: - Helpers

    private static func join(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(relative)" }
        return "\(trimmed)/\(relative)"
    }
}
