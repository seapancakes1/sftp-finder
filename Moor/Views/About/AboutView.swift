import SwiftUI
import AppKit
import Sparkle

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showAcknowledgements = false
    let updater: SPUUpdater

    private var versionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "Version \(short) (\(build))"
    }

    private var copyrightString: String {
        Bundle.main.infoDictionary?["NSHumanReadableCopyright"] as? String ?? "© Moor."
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)

            Text("Moor")
                .font(.title.bold())

            Text("SFTP and FTP servers, in Finder.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Text(versionString)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            Text(copyrightString)
                .font(.caption)
                .foregroundStyle(.tertiary)

            CheckForUpdatesView(updater: updater)
                .controlSize(.small)
                .padding(.top, 2)

            HStack(spacing: 16) {
                Button("Acknowledgements") { showAcknowledgements = true }
                    .buttonStyle(.link)
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 28)
        .frame(width: 320)
        .sheet(isPresented: $showAcknowledgements) {
            AcknowledgementsView()
        }
    }
}

private struct AcknowledgementsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Acknowledgements")
                .font(.title2.bold())

            Text("Moor is built with the following open-source software:")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                credit(
                    name: "Citadel",
                    license: "MIT",
                    purpose: "Pure-Swift SSH/SFTP client.",
                    url: "https://github.com/orlandos-nl/Citadel"
                )
                credit(
                    name: "ZIPFoundation",
                    license: "MIT",
                    purpose: "Reading and writing zip archives.",
                    url: "https://github.com/weichsel/ZIPFoundation"
                )
                credit(
                    name: "libcurl",
                    license: "curl / MIT-style",
                    purpose: "FTP and FTPS transport (system library).",
                    url: "https://curl.se"
                )
            }

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420, height: 320)
    }

    private func credit(name: String, license: String, purpose: String, url: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(name).font(.headline)
                Text("— \(license)").font(.caption).foregroundStyle(.secondary)
            }
            Text(purpose).font(.caption).foregroundStyle(.secondary)
            Text(url).font(.caption2).foregroundStyle(.tertiary).textSelection(.enabled)
        }
    }
}
