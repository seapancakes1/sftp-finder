import SwiftUI
import MoorCore

struct ConnectionDetailView: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    let connection: ServerConnection

    @State private var showDeleteConfirm = false
    @State private var testState: ConnectionFormModel.TestState = .idle
    @State private var mismatchInfo: HostKeyMismatchAlert.MismatchInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(connection.nickname).font(.largeTitle)
                Text("\(connection.networkProtocol.displayName.lowercased())://\(connection.username)@\(connection.host):\(connection.port)")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    labelledRow("Authentication", value: authLabel)
                    if let path = connection.defaultRemotePath {
                        labelledRow("Default path", value: path)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            testSection

            HStack(spacing: 12) {
                Button("Edit") { list.editingConnection = connection }
                    .keyboardShortcut("e", modifiers: .command)
                Button("Delete", role: .destructive) { showDeleteConfirm = true }
                    .keyboardShortcut(.delete, modifiers: .command)
                Spacer()
                Button("Refresh") {
                    Task { await list.refreshFinder(connection) }
                }
                .help("Ask Finder to re-list the remote directory")
                Button("Reveal in Finder") {
                    Task { await list.revealInFinder(connection) }
                }
                .keyboardShortcut("r", modifiers: .command)
            }

            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .confirmationDialog(
            "Delete \"\(connection.nickname)\"?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { try? await list.remove(id: connection.id) }
            }
        } message: {
            Text("This removes the saved connection and its keychain entries. The remote server isn't touched.")
        }
        .hostKeyMismatchAlert($mismatchInfo) {
            await acceptNewHostKey()
        }
    }

    private var authLabel: String {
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
        guard connection.networkProtocol == .sftp else {
            testState = .failure(message: "Only SFTP testing is implemented right now.")
            return
        }
        switch await list.testAndTrackConnection(connection) {
        case .success(let fingerprint): testState = .success(fingerprint: fingerprint)
        case .failure(let message): testState = .failure(message: message)
        case .hostKeyMismatch(let expected, let actualDisplay):
            testState = .failure(message: "The server's identity has changed — review before trusting.")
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
