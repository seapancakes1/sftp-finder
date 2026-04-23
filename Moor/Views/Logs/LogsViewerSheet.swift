import SwiftUI
import AppKit
import MoorCore
import MoorMinecraft

/// Logs viewer. Two-pane layout:
/// - Segmented picker at the top switches between "Latest log" and
///   "Crash reports".
/// - Latest log: toolbar (search + level filter + refresh + copy) +
///   scrollable row list. Rows are monospaced, level-colored, and
///   time-stamped. Continuations (stack trace lines) indent under
///   their parent entry.
/// - Crash reports: master-detail — list on the left, rendered crash
///   body on the right with a Copy button. Auto-selects the newest
///   crash on first open so the user's eye lands on the thing they
///   probably came here to see.
///
/// Non-intrusive: no background polling. User explicitly hits
/// Refresh to pull new bytes. Sheet doesn't keep the connection
/// open between fetches — each refresh opens a fresh SFTP session.
struct LogsViewerSheet: View {
    @ObservedObject var model: LogsViewerModel
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            tabPicker
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 920, height: 640)
        .onAppear { model.start() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.title)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Server Logs")
                    .font(.title3.weight(.semibold))
                Text(model.connection.nickname)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }

    // MARK: - Tab picker

    private var tabPicker: some View {
        HStack {
            Picker("", selection: $model.tab) {
                ForEach(LogsViewerModel.Tab.allCases) { t in
                    Text(tabLabel(t)).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func tabLabel(_ tab: LogsViewerModel.Tab) -> String {
        switch tab {
        case .latestLog: return tab.label
        case .crashReports:
            if case .loaded(let reports) = model.crashPhase, !reports.isEmpty {
                return "\(tab.label) (\(reports.count))"
            }
            return tab.label
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch model.tab {
        case .latestLog: latestLogPane
        case .crashReports: crashReportsPane
        }
    }

    // MARK: - Latest log

    private var latestLogPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            latestLogToolbar
            Divider()
            latestLogBody
        }
    }

    private var latestLogToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search lines…", text: $model.searchText)
                    .textFieldStyle(.plain)
                    .disableAutocorrection(true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(
                RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .frame(maxWidth: 320)

            Menu {
                Button("All levels") { model.levelFilter = nil }
                Button("INFO and above") { model.levelFilter = .info }
                Button("WARN and above") { model.levelFilter = .warn }
                Button("ERROR and above") { model.levelFilter = .error }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                    Text(levelFilterLabel)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Spacer()

            if case .loaded(let tail, _) = model.latestLogPhase {
                tailSizeLabel(tail)
            }

            Button {
                copyRenderedLogToClipboard()
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .disabled(!latestLogIsLoaded)
            .help("Copy the currently-visible lines to the clipboard")

            Button {
                model.refreshLatestLog()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(latestLogIsLoading)
            .keyboardShortcut("r", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var levelFilterLabel: String {
        guard let lvl = model.levelFilter else { return "All levels" }
        return "\(lvl.displayName)+"
    }

    private func tailSizeLabel(_ tail: LogFileFetcher.Tail) -> some View {
        let total = ByteCountFormatter.string(fromByteCount: tail.totalBytes, countStyle: .file)
        let tailBytes = Int64(tail.text.utf8.count)
        let tailSize = ByteCountFormatter.string(fromByteCount: tailBytes, countStyle: .file)
        return Text(tail.isFullFile ? total : "Last \(tailSize) of \(total)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }

    private var latestLogIsLoading: Bool {
        if case .loading = model.latestLogPhase { return true }
        return false
    }

    private var latestLogIsLoaded: Bool {
        if case .loaded = model.latestLogPhase { return true }
        return false
    }

    @ViewBuilder
    private var latestLogBody: some View {
        switch model.latestLogPhase {
        case .idle, .loading:
            loadingView("Fetching logs/latest.log…")
        case .failed(let message):
            errorView(title: "Couldn't load log", message: message)
        case .loaded:
            logRowList
        }
    }

    private var logRowList: some View {
        let filtered = model.filteredLines
        return Group {
            if filtered.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "text.alignleft")
                        .font(.largeTitle)
                        .foregroundStyle(.tertiary)
                    Text(model.searchText.isEmpty
                         ? "No lines at this filter."
                         : "No matches for \"\(model.searchText)\".")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(filtered) { line in
                                LogLineRowView(line: line)
                                    .id(line.id)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onAppear {
                        // Land the user at the bottom — latest entries
                        // are almost always what they came for.
                        if let last = filtered.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Crash reports

    private var crashReportsPane: some View {
        Group {
            switch model.crashPhase {
            case .idle, .loading:
                loadingView("Looking for crash reports…")
            case .failed(let message):
                errorView(title: "Couldn't list crash-reports", message: message)
            case .loaded(let reports):
                if reports.isEmpty {
                    emptyCrashReports
                } else {
                    crashReportsSplit(reports: reports)
                }
            }
        }
    }

    private var emptyCrashReports: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.shield.fill")
                .font(.largeTitle)
                .foregroundStyle(.green)
            Text("No crash reports — nice.")
                .font(.headline)
            Text("Minecraft writes a file under `crash-reports/` when the server falls over.\nThere aren't any on this server.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func crashReportsSplit(reports: [CrashReportLister.Report]) -> some View {
        HStack(spacing: 0) {
            List(selection: Binding<String?>(
                get: { model.selectedCrashID },
                set: { newValue in
                    guard let id = newValue,
                          let report = reports.first(where: { $0.id == id })
                    else { return }
                    model.selectCrash(report)
                }
            )) {
                ForEach(reports) { report in
                    crashRow(report)
                        .tag(report.id)
                }
            }
            .listStyle(.sidebar)
            .frame(width: 280)
            Divider()
            crashBodyPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func crashRow(_ report: CrashReportLister.Report) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(report.filename)
                .font(.callout.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
            if let modifiedAt = report.modifiedAt {
                Text(modifiedAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var crashBodyPane: some View {
        switch model.crashBodyPhase {
        case .idle:
            Text("Pick a crash report from the list.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loading:
            loadingView("Loading crash report…")
        case .failed(_, let message):
            errorView(title: "Couldn't load crash report", message: message)
        case .loaded(_, let text):
            crashTextView(text)
        }
    }

    private func crashTextView(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                Button {
                    copyToClipboard(text)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .help("Copy the full crash report to the clipboard")
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            ScrollView {
                Text(text)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
    }

    // MARK: - Footer / shared

    private var footer: some View {
        HStack {
            Spacer()
            Button("Close") { onDismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }

    private func loadingView(_ label: String) -> some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.large)
            Text(label).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red)
            Text(message).font(.callout).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Clipboard

    private func copyRenderedLogToClipboard() {
        let joined = model.filteredLines.map(\.rawLine).joined(separator: "\n")
        copyToClipboard(joined)
    }

    private func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}
