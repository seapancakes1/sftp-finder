import Foundation
import FileProvider

/// Registers and deregisters `NSFileProviderDomain` objects so saved connections
/// appear in Finder automatically. Domain identifier == connection UUID string,
/// which the File Provider extension uses to look the connection back up.
public struct DomainManager: Sendable {
    public init() {}

    public func register(_ connection: ServerConnection) async throws {
        let domain = Self.domain(for: connection)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            NSFileProviderManager.add(domain) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    public func updateDisplayName(for connection: ServerConnection) async throws {
        // NSFileProviderDomain has no public "update" — remove + re-add is the
        // documented approach when display name changes.
        try? await unregister(id: connection.id)
        try await register(connection)
    }

    public func unregister(id: UUID) async throws {
        let identifier = NSFileProviderDomainIdentifier(id.uuidString)
        let existing = try await domains()
        guard let match = existing.first(where: { $0.identifier == identifier }) else { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            NSFileProviderManager.remove(match) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    /// Calls NSFileProviderManager.signalEnumerator to tell Finder a directory
    /// has changed. The enumerator then re-lists the remote.
    public func signalRefresh(for id: UUID, container: NSFileProviderItemIdentifier = .rootContainer) async {
        guard let manager = await manager(for: id) else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.signalEnumerator(for: container) { _ in cont.resume() }
        }
    }

    public func userVisibleURL(for id: UUID) async throws -> URL? {
        guard let manager = await manager(for: id) else { return nil }
        return try await manager.getUserVisibleURL(for: .rootContainer)
    }

    public func domains() async throws -> [NSFileProviderDomain] {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[NSFileProviderDomain], Error>) in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: domains) }
            }
        }
    }

    /// NSFileProviderDomain/Manager aren't Sendable, so we keep them local to the
    /// call site rather than returning them across async boundaries.
    private func manager(for id: UUID) async -> NSFileProviderManager? {
        let identifier = NSFileProviderDomainIdentifier(id.uuidString)
        return await withCheckedContinuation { (cont: CheckedContinuation<NSFileProviderManager?, Never>) in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
                let match = domains.first(where: { $0.identifier == identifier })
                cont.resume(returning: match.flatMap(NSFileProviderManager.init(for:)))
            }
        }
    }

    static func domain(for connection: ServerConnection) -> NSFileProviderDomain {
        NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(connection.id.uuidString),
            displayName: connection.nickname
        )
    }
}
