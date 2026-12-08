import FileProviderUI
import SwiftUI
import MoorCore

/// Moor's windows inside Finder: "Sign In…" and "Server Status…" from the
/// context menu, and the sign-in sheet macOS opens by itself when browsing
/// a server fails with `notAuthenticated` (`prepare(forError:)`).
///
/// This process is short-lived and separate from the File Provider
/// extension. It talks to it the same way the app does: the shared
/// Keychain for passwords, and App Group state (credential revision,
/// rescan requests) plus a working-set signal to make it act right away.
final class ActionViewController: FPUIActionExtensionViewController {
    static let signInAction = "io.moor.Moor.signIn"
    static let statusAction = "io.moor.Moor.status"

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: PanelView.width, height: 200))
    }

    override func prepare(forAction actionIdentifier: String, itemIdentifiers: [NSFileProviderItemIdentifier]) {
        let mode: PanelModel.Mode = actionIdentifier == Self.statusAction ? .status : .signIn
        present(PanelModel(mode: mode, domainIdentifier: extensionContext.domainIdentifier?.rawValue,
                           itemIdentifiers: itemIdentifiers, actions: actions()))
    }

    override func prepare(forError error: Error) {
        // Only `notAuthenticated` brings the system here. The error doesn't
        // say which server; the model picks the one that needs a sign-in.
        present(PanelModel(mode: .signIn, domainIdentifier: extensionContext.domainIdentifier?.rawValue,
                           itemIdentifiers: [], actions: actions()))
    }

    private func actions() -> PanelModel.Actions {
        PanelModel.Actions(
            finish: { [weak self] in self?.extensionContext.completeRequest() },
            cancel: { [weak self] in
                self?.extensionContext.cancelRequest(withError: NSError(
                    domain: FPUIErrorDomain, code: Int(FPUIExtensionErrorCode.userCancelled.rawValue)))
            }
        )
    }

    private func present(_ model: PanelModel) {
        children.forEach { $0.view.removeFromSuperview(); $0.removeFromParent() }
        let hosting = NSHostingController(rootView: PanelView(model: model))
        // The panel grows when a message appears: follow SwiftUI's size.
        hosting.sizingOptions = [.preferredContentSize]
        addChild(hosting)
        let host = hosting.view
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        preferredContentSize = host.fittingSize
        Task { await model.load() }
    }

    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        super.preferredContentSizeDidChange(for: viewController)
        preferredContentSize = viewController.preferredContentSize
    }
}
