import SwiftUI

struct OnboardingView: View {
    @Environment(\.dismiss) private var dismiss
    let onGetStarted: () -> Void

    @State private var showSFTPExplainer = false

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "sailboat.fill")
                .font(.system(size: 72))
                .foregroundStyle(.tint)

            VStack(spacing: 6) {
                Text("Moor")
                    .font(.largeTitle.bold())
                Text("Mount SFTP and FTP servers in Finder like local folders.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }

            Spacer().frame(height: 8)

            Button("Add Your First Server") {
                dismiss()
                onGetStarted()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)

            Button("What is SFTP?") { showSFTPExplainer = true }
                .buttonStyle(.link)
                .popover(isPresented: $showSFTPExplainer, arrowEdge: .top) {
                    SFTPExplainer()
                }

            Spacer()

            Button("Skip for now") { dismiss() }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 16)
        }
        .frame(minWidth: 440, minHeight: 460)
        .padding(24)
    }
}

private struct SFTPExplainer: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SFTP, in plain English").font(.headline)
            Text("SFTP (Secure File Transfer Protocol) is how you copy files back and forth to a server over an encrypted connection — the same kind of connection SSH uses. Hosting providers, VPSes, and shared hosting accounts almost always offer it.")
            Text("If you've been given a host (like ") +
            Text("sftp.example.com").font(.system(.body, design: .monospaced)) +
            Text("), a username, and either a password or a \".pem\" / \".ssh\" key file, that's an SFTP account.")
            Text("Moor connects to that account and makes the remote files look like a folder on your Mac.")
        }
        .frame(width: 340)
        .padding(14)
    }
}
