import SwiftUI
import AppKit
import UniformTypeIdentifiers
import MoorCore

struct ConnectionDetailView: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    let connection: ServerConnection

    @State private var showDeleteConfirm = false
    @State private var testState: ConnectionFormModel.TestState = .idle
    @State private var mismatchInfo: HostKeyMismatchAlert.MismatchInfo?
    @State private var didCopy = false
    @State private var isDropTargeted = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(connection.nickname).font(.largeTitle)
                    HStack(spacing: 6) {
                        Text(connectionURLString)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button {
                            copyURL()
                        } label: {
                            Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Copy URL")
                        .accessibilityLabel(didCopy ? "Copied" : "Copy URL")
                    }
                    (Text("Authentication: ") + Text(authMethodLabel).italic())
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    ConnectionDetailBadgeStrip(connection: connection)
                    lastSyncedRow
                }

                if let path = connection.defaultRemotePath {
                    GroupBox {
                        labelledRow("Default path", value: path)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                if list.needsKeyReimport(connection) {
                    keyReimportBanner
                }

                syncIssuesSection

                ConnectionDetailPluginSections(connection: connection)

                ConnectionDropZone(connection: connection)

                testSection

                HStack(spacing: 12) {
                    Button("Edit") { list.editingConnection = connection }
                        .keyboardShortcut("e", modifiers: .command)
                    Button("Delete", role: .destructive) { showDeleteConfirm = true }
                        .keyboardShortcut(.delete, modifiers: .command)
                        .tint(.red)
                    Spacer()
                    // Refresh moved into the title block's "Last synced" row.
                    Button("Show in Finder") {
                        Task { await list.revealInFinder(connection) }
                    }
                    .keyboardShortcut("r", modifiers: .command)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(0.06))
                    )
                    .overlay {
                        Label("Drop modpack or jars", systemImage: "shippingbox.and.arrow.backward")
                            .font(.headline)
                            .foregroundStyle(.tint)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .confirmationDialog(
            "Delete \"\(connection.nickname)\"?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { try? await list.remove(id: connection.id) }
            }
        } message: {
            Text("This removes the saved connection and its password. Files on the server are untouched.")
        }
        .hostKeyMismatchAlert($mismatchInfo) {
            await acceptNewHostKey()
        }
    }

    private var connectionURLString: String {
        "\(connection.networkProtocol.displayName.lowercased())://\(connection.username)@\(connection.host):\(connection.port)"
    }

    private func copyURL() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(connectionURLString, forType: .string)
        didCopy = true
        Task {
            try? await Task.sleep(for: .milliseconds(1200))
            didCopy = false
        }
    }

    private var authMethodLabel: String {
        switch connection.authentication {
        case .password: return "Password"
        case .privateKey(let url, let ref):
            return "Private key (\(url.lastPathComponent))" + (ref != nil ? " · passphrase" : "")
        }
    }

    private func labelledRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            Text(value)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var urls: [URL] = []
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { urls.append(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            list.handleDrop(urls, onto: connection)
        }
        return !providers.isEmpty
    }

    /// Finder freshness: the sync extension's observed health and when it
    /// last heard from the server. While Finder is showing the server, the
    /// extension re-checks open folders every few seconds, so "checked 3s
    /// ago" means the Finder view really is current.
    @ViewBuilder
    private var lastSyncedRow: some View {
        let sync = list.syncStatus(for: connection.id)
        HStack(spacing: 6) {
            Image(systemName: freshnessSymbol(sync))
                .font(.callout)
                .foregroundStyle(freshnessColor(sync))
            Text(freshnessText(sync))
                .font(.callout)
                .foregroundStyle(.secondary)
                .help(sync?.message ?? "")
            Button("Refresh") {
                Task { await list.refreshFinder(connection) }
            }
            .controlSize(.small)
            .help("Re-check this server's folders in Finder now")
        }
        .padding(.top, 2)
    }

    private func freshnessText(_ sync: ServerSyncStatus?) -> String {
        guard let sync else { return "Not opened in Finder yet" }
        let contact = sync.lastContact.map { "checked \(RelativeTime.short($0))" }
        switch sync.health {
        case .connected:
            return ["Finder is up to date", contact].compactMap { $0 }.joined(separator: " · ")
        case .offline:
            return ["Server unreachable", sync.lastContact.map { "last contact \(RelativeTime.short($0))" }]
                .compactMap { $0 }.joined(separator: " · ")
        case .signInProblem:
            return "Sign-in problem: Finder can't update"
        case .unknown:
            return contact.map { "Finder \($0)" } ?? "Waiting for Finder"
        }
    }

    private func freshnessSymbol(_ sync: ServerSyncStatus?) -> String {
        switch sync?.health {
        case .connected: return "checkmark.circle"
        case .offline: return "wifi.exclamationmark"
        case .signInProblem: return "key.slash"
        case .unknown, nil: return "clock.arrow.circlepath"
        }
    }

    private func freshnessColor(_ sync: ServerSyncStatus?) -> Color {
        switch sync?.health {
        case .connected: return .green
        case .offline: return .orange
        case .signInProblem: return .red
        case .unknown, nil: return .secondary
        }
    }

    /// "Sync Issues" panel — visible only when the FPE has recorded
    /// failed uploads/modifications/deletes for this connection. Tinted
    /// orange so it draws the eye; rows show a Dismiss button so the
    /// user can clear individual entries after acknowledging them.
    /// Connections saved before Moor kept SSH keys in the Keychain.
    private var keyReimportBanner: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "key.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Choose your SSH key again").font(.headline)
                    Text("Finder can't open key files on disk, so Moor keeps a copy of the key in your Keychain. Choose the key once in Edit to let Finder sign in.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("Edit…") { list.editingConnection = connection }
                    .controlSize(.small)
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private var syncIssuesSection: some View {
        let _ = list.syncFailureVersion
        let failures = list.syncFailures(for: connection.id)
        if !failures.isEmpty {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Sync Issues", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Clear all") {
                            list.clearAllSyncFailures(for: connection.id)
                        }
                        .controlSize(.small)
                    }
                    Text("Some changes in Finder couldn't be applied to the server as-is. Nothing was deleted: your copies are still on this Mac or saved beside the original.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Divider()
                    ForEach(failures.reversed()) { failure in
                        syncIssueRow(failure)
                    }
                }
                .padding(.vertical, 4)
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.orange.opacity(0.08))
            )
        }
    }

    @ViewBuilder
    private func syncIssueRow(_ failure: SyncFailure) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: failure.kind == .conflict ? "doc.on.doc.fill" : "doc.fill")
                .foregroundStyle(.orange)
                .font(.callout)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(failure.filename)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(failure.kind == .conflict ? "Edited in two places" : "\(failure.kind.verb) failed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(RelativeTime.short(failure.at))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(failure.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Text(failure.path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button("Dismiss") {
                list.dismissSyncFailure(failure.id, on: connection.id)
            }
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var testSection: some View {
        GroupBox {
            HStack(spacing: 10) {
                Button("Test Connection") { Task { await runTest() } }
                    .disabled(testState == .testing)
                switch testState {
                case .idle: EmptyView()
                case .testing: ProgressView().controlSize(.small)
                case .success(let fp):
                    Label(fp, systemImage: "checkmark.circle.fill")
                        .font(.caption.monospaced())
                        .foregroundStyle(.green)
                        .textSelection(.enabled)
                case .failure(let msg):
                    Label(msg, systemImage: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Spacer()
            }
        }
    }

    private func runTest() async {
        testState = .testing
        switch await list.testAndTrackConnection(connection) {
        case .success(let fingerprint): testState = .success(fingerprint: fingerprint)
        case .failure(let message): testState = .failure(message: message)
        case .hostKeyMismatch(let expected, let actualDisplay):
            testState = .failure(message: "The server's identity has changed. Review before trusting.")
            mismatchInfo = .init(expected: expected, actualDisplay: actualDisplay)
        }
    }

    private func acceptNewHostKey() async {
        testState = .testing
        switch await list.acceptNewHostKey(for: connection) {
        case .success(let fp): testState = .success(fingerprint: fp)
        case .failure(let msg): testState = .failure(message: msg)
        case .hostKeyMismatch: testState = .failure(message: "Host key still mismatches after retry.")
        }
    }
}
