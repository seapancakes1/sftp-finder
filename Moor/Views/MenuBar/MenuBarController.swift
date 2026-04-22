import AppKit
import Combine
import MoorCore

/// AppKit-based menu bar host. We can't use SwiftUI's `MenuBarExtra` with an
/// `@AppStorage`-backed `isInserted` binding — it triggers an infinite
/// scene-graph update loop on macOS. `NSStatusItem` gives us the same UX
/// without that pitfall, plus the ability to create / destroy the icon
/// live in response to the user's preference.
///
/// Marked @MainActor because AppKit's status item + menu are main-thread only
/// and we reach into @MainActor-isolated `ConnectionListViewModel` state.
@MainActor
final class MenuBarController {
    private var statusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []
    private var defaultsObserver: NSObjectProtocol?

    private weak var list: ConnectionListViewModel?
    private var openMainWindow: (() -> Void)?

    init() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyVisibility()
        }
        applyVisibility()
    }

    deinit {
        if let observer = defaultsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
        }
    }

    /// Called from MoorApp once the view hierarchy exists so the menu can
    /// observe the real connection list and route menu clicks back to the
    /// main window.
    func bind(list: ConnectionListViewModel, openMainWindow: @escaping () -> Void) {
        self.list = list
        self.openMainWindow = openMainWindow

        cancellables.removeAll()
        list.$connections
            .combineLatest(list.$statuses)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.rebuildMenu() }
            .store(in: &cancellables)
        rebuildMenu()
    }

    // MARK: - Visibility

    private func applyVisibility() {
        let show = UserDefaults.standard.object(forKey: "moor.showMenuBarIcon") as? Bool ?? true
        let hasItem = statusItem != nil
        if show && !hasItem {
            createStatusItem()
        } else if !show && hasItem {
            destroyStatusItem()
        }
    }

    private func createStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let image = NSImage(systemSymbolName: "sailboat.fill", accessibilityDescription: "Moor")
        image?.isTemplate = true
        item.button?.image = image
        statusItem = item
        rebuildMenu()
    }

    private func destroyStatusItem() {
        guard let item = statusItem else { return }
        NSStatusBar.system.removeStatusItem(item)
        statusItem = nil
    }

    // MARK: - Menu construction

    private func rebuildMenu() {
        guard let item = statusItem else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let connections = list?.connections ?? []

        if connections.isEmpty {
            let empty = NSMenuItem(title: "No connections yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            let header = NSMenuItem(title: "CONNECTIONS", action: nil, keyEquivalent: "")
            header.isEnabled = false
            header.attributedTitle = NSAttributedString(
                string: "CONNECTIONS",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            )
            menu.addItem(header)
            for connection in connections {
                let status = list?.status(for: connection) ?? .disconnected
                let row = NSMenuItem(
                    title: connection.nickname,
                    action: #selector(revealConnection(_:)),
                    keyEquivalent: ""
                )
                row.target = self
                row.representedObject = connection.id
                row.image = statusDotImage(for: status)
                row.toolTip = "\(connection.networkProtocol.displayName.lowercased())://\(connection.host):\(connection.port)"
                menu.addItem(row)
            }
        }

        menu.addItem(.separator())

        let openMoorItem = NSMenuItem(
            title: "Open Moor",
            action: #selector(openMoor),
            keyEquivalent: ""
        )
        openMoorItem.target = self
        menu.addItem(openMoorItem)

        let addItem = NSMenuItem(
            title: "Add Connection…",
            action: #selector(addConnection),
            keyEquivalent: "n"
        )
        addItem.keyEquivalentModifierMask = [.command]
        addItem.target = self
        menu.addItem(addItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Moor",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)

        item.menu = menu
    }

    // MARK: - Menu actions

    @objc private func revealConnection(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let list,
              let connection = list.connections.first(where: { $0.id == id }) else { return }
        Task { @MainActor in
            await list.revealInFinder(connection)
        }
    }

    @objc private func openMoor() {
        openMainWindow?()
    }

    @objc private func addConnection() {
        openMainWindow?()
        Task { @MainActor in
            list?.addConnectionRequested = true
        }
    }

    // MARK: - Status dot

    private func statusDotImage(for status: ConnectionStatus) -> NSImage? {
        let size = NSSize(width: 10, height: 10)
        let image = NSImage(size: size)
        image.lockFocus()
        let color: NSColor = {
            switch status {
            case .disconnected: return .tertiaryLabelColor
            case .connecting: return .systemYellow
            case .connected: return .systemGreen
            case .failed: return .systemRed
            }
        }()
        color.setFill()
        let rect = NSRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
        NSBezierPath(ovalIn: rect).fill()
        image.unlockFocus()
        return image
    }
}
