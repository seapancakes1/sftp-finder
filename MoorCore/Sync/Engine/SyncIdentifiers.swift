import Foundation

/// What a File Provider domain shows at its root.
///
/// - `umbrella`: the default "Moor" location. Its root lists one folder per
///   server whose `finderPresentation` is `.umbrella`.
/// - `single`: a server the user chose to show as its own Finder location.
///   The domain root *is* that server's root folder.
public enum SyncDomainKind: Sendable, Hashable {
    case umbrella
    case single(serverID: UUID)

    public static let umbrellaDomainIdentifier = "moor-root"
    private static let singlePrefix = "server-"

    public var domainIdentifier: String {
        switch self {
        case .umbrella: return Self.umbrellaDomainIdentifier
        case .single(let id): return Self.singlePrefix + id.uuidString
        }
    }

    public init?(domainIdentifier: String) {
        if domainIdentifier == Self.umbrellaDomainIdentifier {
            self = .umbrella
        } else if domainIdentifier.hasPrefix(Self.singlePrefix),
                  let id = UUID(uuidString: String(domainIdentifier.dropFirst(Self.singlePrefix.count))) {
            self = .single(serverID: id)
        } else {
            return nil
        }
    }
}

/// Engine-side item identity. Raw values are what File Provider sees as
/// `NSFileProviderItemIdentifier` (the adapter maps `.root` to
/// `.rootContainer` and `.workingSet` to `.workingSet`).
///
/// Identifiers are stable for an object's lifetime: a row ID never changes
/// when the object is renamed or moved. That fixes v1's path-based scheme,
/// in which a rename looked like a merge into a different item.
public enum SyncItemID: Hashable, Sendable, CustomStringConvertible {
    /// The domain root.
    case root
    /// The working-set pseudo-container.
    case workingSet
    /// A server folder inside the umbrella domain.
    case server(UUID)
    /// Any other remote object, by metadata-store row ID.
    case row(Int64)

    public var isServer: Bool {
        if case .server = self { return true }
        return false
    }

    public static let rootRawValue = "NSFileProviderRootContainerItemIdentifier"
    public static let workingSetRawValue = "NSFileProviderWorkingSetContainerItemIdentifier"

    public var rawValue: String {
        switch self {
        case .root: return Self.rootRawValue
        case .workingSet: return Self.workingSetRawValue
        case .server(let id): return "s:" + id.uuidString
        case .row(let id): return "i:" + String(id)
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case Self.rootRawValue: self = .root
        case Self.workingSetRawValue: self = .workingSet
        default:
            if rawValue.hasPrefix("s:"), let id = UUID(uuidString: String(rawValue.dropFirst(2))) {
                self = .server(id)
            } else if rawValue.hasPrefix("i:"), let row = Int64(rawValue.dropFirst(2)) {
                self = .row(row)
            } else {
                return nil
            }
        }
    }

    public var description: String { rawValue }
}
