import SwiftUI

struct EmptyDetailView: View {
    @EnvironmentObject private var viewModel: ConnectionListViewModel

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "sailboat")
                .font(.system(size: 56))
                .foregroundStyle(.tertiary)
            Text("Drop anchor on a remote server")
                .font(.title2)
            Text("Mount SFTP and FTP servers in Finder like local folders.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Add Your First Server") {
                viewModel.addConnectionRequested = true
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
