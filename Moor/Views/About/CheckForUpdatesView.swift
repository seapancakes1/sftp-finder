import SwiftUI
import Sparkle

/// SwiftUI wrapper around Sparkle's `SPUUpdater`. Observes `canCheckForUpdates`
/// so the "Check for Updates…" button disables itself while Sparkle is already
/// busy (network in flight, user prompt on screen, etc.).
///
/// Used in two places:
/// 1. `CommandGroup(after: .appInfo)` in MoorApp — gives the standard Apple-menu
///    "Check for Updates…" item users expect.
/// 2. `AboutView` — same button, so the About window is a self-contained update
///    UI without needing to hunt through menus.
struct CheckForUpdatesView: View {
    @ObservedObject private var viewModel: CheckForUpdatesViewModel
    private let updater: SPUUpdater

    init(updater: SPUUpdater) {
        self.updater = updater
        self.viewModel = CheckForUpdatesViewModel(updater: updater)
    }

    var body: some View {
        Button("Check for Updates…") {
            updater.checkForUpdates()
        }
        .disabled(!viewModel.canCheckForUpdates)
    }
}

final class CheckForUpdatesViewModel: ObservableObject {
    @Published var canCheckForUpdates = false

    init(updater: SPUUpdater) {
        updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }
}
