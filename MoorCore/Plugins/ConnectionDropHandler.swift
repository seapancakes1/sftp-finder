import Foundation

/// Plugin contract for handling a set of file URLs dropped onto a connection's
/// detail view in the main app. The app iterates enabled handlers in
/// registration order; the first handler whose `canHandle` returns true is
/// asked to `resolve` the drop into a `ConnectionDropAction`.
///
/// Keeping the protocol out of the SwiftUI layer (no `AnyView` return) lets
/// the main app retain control of sheet presentation, while a closed-universe
/// `ConnectionDropAction.Kind` enum keeps us type-safe at the switch site.
/// When a new drop type lands in a future phase, add a case.
public protocol ConnectionDropHandler: MoorPlugin {
    /// Synchronous fast check — called on drop hover AND on drop-finalize.
    func canHandle(fileURLs: [URL]) -> Bool

    /// Returns a drop action the app should surface, or nil to decline.
    /// Called only after `canHandle` returns true.
    func resolve(fileURLs: [URL], connection: ServerConnection) -> ConnectionDropAction?
}

/// Sum of everything a plugin can ask the main app to do with a drop. Each
/// case maps 1:1 to a specific sheet the app knows how to present.
public struct ConnectionDropAction: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let kind: Kind

    public enum Kind: Sendable, Equatable {
        case installModpack(fileURL: URL, connectionID: UUID)
        /// A raw set of `.jar` files to upload to the server. Can come
        /// from a loose folder of jars, a plain zip containing jars, or
        /// one or more individual `.jar` files dropped at once. `target`
        /// controls which server folder they land in (`mods/` or
        /// `plugins/`) — decided by the drop handler by sniffing each
        /// jar's internal manifests in M7.
        case uploadJars(sourceURLs: [URL], target: JarTarget, connectionID: UUID)
    }

    public init(kind: Kind) {
        self.id = UUID()
        self.kind = kind
    }
}
