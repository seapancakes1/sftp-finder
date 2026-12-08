import SwiftUI
import MoorCore

/// The window Finder shows for Moor's "Sign In…" and "Server Status…".
struct PanelView: View {
    static let width: CGFloat = 440

    @ObservedObject var model: PanelModel

    var body: some View {
        content
            .padding(20)
            .frame(width: Self.width)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Loading…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 60)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 16) {
                Header(symbol: "exclamationmark.triangle.fill", tint: .orange, title: "Moor", subtitle: message)
                HStack {
                    Spacer()
                    Button("OK") { model.actions.finish() }.keyboardShortcut(.defaultAction)
                }
            }
        case .choose(let servers):
            ChooseServer(model: model, servers: servers)
        case .signIn(let server):
            SignIn(model: model, server: server)
        case .status(let server):
            Status(model: model, server: server)
        }
    }
}

private struct Header: View {
    var symbol: String
    var tint: Color
    var title: String
    var subtitle: String?

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 30))
                .foregroundStyle(tint)
                .frame(width: 38)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if let subtitle {
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

private struct ChooseServer: View {
    @ObservedObject var model: PanelModel
    var servers: [ServerConnection]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Header(symbol: "server.rack", tint: .accentColor, title: "Which server?",
                   subtitle: model.mode == .signIn ? "Choose the server to sign in to." : "Choose a server.")
            VStack(spacing: 6) {
                ForEach(servers, id: \.id) { server in
                    Button {
                        model.choose(server)
                    } label: {
                        HStack {
                            Text(server.nickname)
                            Spacer()
                            Text(server.host).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { model.actions.cancel() }.keyboardShortcut(.cancelAction)
            }
        }
    }
}

private struct SignIn: View {
    @ObservedObject var model: PanelModel
    var server: ServerConnection
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Header(symbol: "person.badge.key.fill", tint: .orange, title: "Sign in to \(server.nickname)",
                   subtitle: subtitle)
            if usesPassword {
                VStack(alignment: .leading, spacing: 6) {
                    SecureField("Password", text: $model.password)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .disabled(model.isWorking)
                        .onSubmit { Task { await model.signIn(server) } }
                    if let problem = model.problem {
                        Text(problem)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Button("Open Moor") { model.openMoor(server) }
                Spacer()
                if model.isWorking { ProgressView().controlSize(.small) }
                Button("Cancel") { model.actions.cancel() }.keyboardShortcut(.cancelAction)
                if usesPassword {
                    Button("Sign In") { Task { await model.signIn(server) } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canSubmitPassword)
                }
            }
        }
        .onAppear { focused = true }
    }

    private var usesPassword: Bool {
        if case .password = server.authentication { return true }
        return false
    }

    private var subtitle: String {
        if usesPassword {
            return "Enter the password for \(server.username) on \(server.host). Changes waiting on this Mac upload once you're signed in."
        }
        return "\(server.nickname) signs in with a key file. Open Moor to choose a key or enter its passphrase."
    }
}

private struct Status: View {
    @ObservedObject var model: PanelModel
    var server: ServerConnection

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Header(symbol: look.symbol, tint: look.tint, title: server.nickname, subtitle: look.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Server", "\(server.username)@\(server.host):\(server.port)")
                if let contact = model.status?.lastContact {
                    row("Last connected", contact.formatted(.relative(presentation: .named)))
                }
                if let message = model.status?.message, health != .connected {
                    row("Problem", message)
                }
            }
            .font(.callout)
            if let explanation = look.explanation {
                Text(explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let problem = model.problem {
                Text(problem).font(.callout).foregroundStyle(.orange)
            }
            HStack {
                Button("Open Moor") { model.openMoor(server) }
                Spacer()
                if model.isWorking { ProgressView().controlSize(.small) }
                switch health {
                case .offline, .unknown:
                    Button("Try Now") { Task { await model.tryNow(server) } }.disabled(model.isWorking)
                case .signInProblem:
                    Button("Sign In…") { model.showSignIn(server) }
                case .connected:
                    EmptyView()
                }
                Button("Done") { model.actions.finish() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private var health: ServerSyncStatus.Health { model.status?.health ?? .unknown }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var look: (symbol: String, tint: Color, headline: String, explanation: String?) {
        switch health {
        case .connected:
            return ("checkmark.circle.fill", .green, "Connected", nil)
        case .offline:
            let since = model.status.map { " since \($0.updatedAt.formatted(date: .omitted, time: .shortened))" } ?? ""
            return ("wifi.exclamationmark", .orange, "Offline\(since)",
                    "Changes you make here stay on this Mac and upload automatically when the server is back. Files you've opened before still open.")
        case .signInProblem:
            return ("person.badge.key.fill", .orange, "Sign-in needed",
                    "The server stopped accepting Moor's sign-in. Your changes stay on this Mac until you sign in again.")
        case .unknown:
            return ("questionmark.circle", .secondary, "Not checked yet",
                    "Moor connects when you open the folder.")
        }
    }
}
