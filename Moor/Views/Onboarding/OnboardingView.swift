import SwiftUI
import AppKit

struct OnboardingView: View {
    @Environment(\.dismiss) private var dismiss
    let onGetStarted: () -> Void

    @State private var showSFTPExplainer = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "sailboat.fill")
                .font(.system(size: 44))
                .foregroundStyle(.tint)

            Text("Moor")
                .font(.title.bold())

            Text("Mount SFTP and FTP servers in Finder like local folders.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)

            FinderSidebarTip()

            Button("Add Your First Server") {
                dismiss()
                onGetStarted()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 4)

            Button("What is SFTP?") { showSFTPExplainer = true }
                .buttonStyle(.link)
                .font(.callout)
                .popover(isPresented: $showSFTPExplainer, arrowEdge: .top) {
                    SFTPExplainer()
                }

            Button("Skip for now") { dismiss() }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.top, 2)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 22)
        .frame(width: 360)
    }
}

/// One-time nudge to enable macOS's "Cloud Storage" sidebar section. Without
/// that checkbox, NSFileProviderDomains (including Moor) are hidden from
/// Finder's sidebar even when registered — and users reasonably conclude the
/// app is broken.
struct FinderSidebarTip: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("One quick Finder setting", systemImage: "info.circle.fill")
                .font(.caption.bold())
                .foregroundStyle(.tint)

            Text("In Finder → Settings → Sidebar, make sure **Cloud Storage** is checked. Moor appears under Locations there.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                let finderURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
                NSWorkspace.shared.openApplication(at: finderURL, configuration: .init(), completionHandler: nil)
            } label: {
                Text("Open Finder")
                    .font(.caption)
            }
            .buttonStyle(.link)
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor.opacity(0.2))
        )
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
