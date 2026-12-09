import Darwin
import FileProvider
import Foundation

/// Keeps Finder from showing server files Moor can't vouch for.
///
/// macOS has no way to lock a File Provider folder: a disconnected domain
/// stays browsable, and taking away "list contents" doesn't stop reading.
/// What works is eviction: an evicted file or folder is dataless, so
/// opening it asks the extension, which lists or downloads it live, or
/// refuses with an explanation while the server can't be reached. So
/// "locking" a folder means evicting what's downloaded inside it. Items
/// with changes not yet uploaded, or open in an app, can't be evicted and
/// stay as they are.
///
/// The extension decides what it can't vouch for (`SyncEngine.lockTargets`,
/// published with its heartbeat). The app and the background agent evict,
/// because the system calls into the extension while it evicts.
public enum FinderLockPlanner {
    /// Stands for every server in a domain.
    public static let wholeDomain = NSFileProviderItemIdentifier.rootContainer.rawValue
    /// An extension still not running this long after the first attempt to
    /// wake it is treated as broken: nothing keeps its folders current.
    public static let deadAfter: TimeInterval = 300

    /// What to evict for one domain.
    ///
    /// - Parameters:
    ///   - heartbeat: The domain's last heartbeat; nil if its extension
    ///     never ran (nothing of it is on disk to be stale).
    ///   - wakingSince: When the watchdog first tried to wake the extension
    ///     in the current outage, or nil if it hasn't had to.
    public static func targets(
        heartbeat: SyncSharedState.Heartbeat?,
        wakingSince: Date?,
        at now: Date,
        staleAfter: TimeInterval
    ) -> [String] {
        guard let heartbeat else { return [] }
        let running = !heartbeat.hasEnded && now.timeIntervalSince(heartbeat.aliveAt) <= staleAfter
        if !running, let wakingSince, now.timeIntervalSince(wakingSince) >= deadAfter {
            return [wholeDomain]
        }
        return heartbeat.lockTargets ?? []
    }
}

/// Evicts downloaded items in Moor's Finder locations (see
/// `FinderLockPlanner`).
public actor FinderEvictor {
    /// Longest wait for one eviction. The system has been seen to take
    /// minutes evicting a folder holding a file that was waiting to upload.
    private let perItemTimeout: TimeInterval

    public init(perItemTimeout: TimeInterval = 10) {
        self.perItemTimeout = perItemTimeout
    }

    /// Evicts everything downloaded under `identifier` (a whole domain for
    /// `FinderLockPlanner.wholeDomain`), item by item where needed. Returns
    /// whether everything was evicted; false when something was skipped
    /// (not uploaded yet, open in an app, timed out) or `deadline` passed.
    public func evict(_ identifier: String, in domain: NSFileProviderDomain, deadline: Date) async -> Bool {
        guard let manager = NSFileProviderManager(for: domain) else { return false }
        let id = NSFileProviderItemIdentifier(identifier)
        let isRoot = id == .rootContainer
        let url: URL
        do {
            url = try await manager.getUserVisibleURL(for: id)
        } catch {
            // Not on disk (never materialized, or gone): nothing to evict.
            return true
        }
        // The URL is security-scoped: a sandboxed process can read through
        // it (here, list a folder's contents) only while it says so. Without
        // this, listing a domain's root fails with "no permission".
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return await evictTree(url: url, id: id, isRoot: isRoot, manager: manager, deadline: deadline)
    }

    /// Evicts every server in every domain it's given; used when nothing
    /// will keep Finder current (the app quits with background updates off).
    public func evictEverything(in domains: [NSFileProviderDomain], deadline: Date) async -> Bool {
        var complete = true
        for domain in domains {
            let done = await evict(FinderLockPlanner.wholeDomain, in: domain, deadline: deadline)
            complete = complete && done
        }
        return complete
    }

    private func evictTree(
        url: URL, id: NSFileProviderItemIdentifier, isRoot: Bool,
        manager: NSFileProviderManager, deadline: Date
    ) async -> Bool {
        guard Date() < deadline else { return false }
        guard let info = Self.lstatInfo(url) else { return true }
        if !isRoot {
            if info.dataless { return true }
            switch await evictOnce(id, manager: manager) {
            case .evicted:
                return true
            case .failed(let error) where !info.directory:
                MoorLog.app.info("Couldn't evict \(url.lastPathComponent, privacy: .private): \(String(describing: error), privacy: .public)")
                return false
            case .failed, .timedOut:
                guard info.directory else { return false }
                // A folder stops at its first item that can't be evicted:
                // go through its contents one by one.
            }
        }
        guard info.directory else { return false }
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])
        } catch {
            MoorLog.app.error("Couldn't list \(url.lastPathComponent, privacy: .private) to evict it: \(String(describing: error), privacy: .public)")
            return false
        }
        var complete = true
        for child in children {
            guard let childID = await Self.identifier(for: child) else {
                complete = false
                continue
            }
            let done = await evictTree(url: child, id: childID, isRoot: false, manager: manager, deadline: deadline)
            complete = complete && done
        }
        if complete && !isRoot {
            // Its contents are gone; now the folder itself can go.
            if case .evicted = await evictOnce(id, manager: manager) { return true }
            return false
        }
        return complete
    }

    private enum Outcome {
        case evicted
        case failed(Error)
        case timedOut
    }

    /// `evictItem` with a timeout. A call that times out keeps running in
    /// the system; only the wait is abandoned.
    private func evictOnce(_ id: NSFileProviderItemIdentifier, manager: NSFileProviderManager) async -> Outcome {
        let timeout = perItemTimeout
        return await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
            let once = ResumeOnce(continuation)
            manager.evictItem(identifier: id) { error in
                once.resume(error.map { .failed($0) } ?? .evicted)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.resume(.timedOut)
            }
        }
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome, Never>?

        init(_ continuation: CheckedContinuation<Outcome, Never>) {
            self.continuation = continuation
        }

        func resume(_ outcome: Outcome) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: outcome)
        }
    }

    private static func identifier(for url: URL) async -> NSFileProviderItemIdentifier? {
        await withCheckedContinuation { continuation in
            NSFileProviderManager.getIdentifierForUserVisibleFile(at: url) { identifier, _, _ in
                continuation.resume(returning: identifier)
            }
        }
    }

    /// Kind and materialization from `lstat`, which never downloads
    /// anything (listing a dataless folder would).
    private static func lstatInfo(_ url: URL) -> (directory: Bool, dataless: Bool)? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let directory = (info.st_mode & S_IFMT) == S_IFDIR
        let dataless = (info.st_flags & UInt32(SF_DATALESS)) != 0
        return (directory, dataless)
    }
}
