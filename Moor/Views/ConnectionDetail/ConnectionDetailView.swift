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
                }

                if let path = connection.defaultRemotePath {
                    GroupBox {
                        labelledRow("Default path", value: path)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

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
                    Button("Refresh") {
                        Task { await list.refreshFinder(connection) }
                    }
                    .help("Reload this folder in Finder")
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
