import Foundation
import MoorCore

/// Wakes File Provider extension instances the system ended while they
/// still had folders to keep fresh.
///
/// Remote changes reach Finder only through the extension's own polling,
/// which runs only while its process does. Each instance publishes a
/// heartbeat every 15 s; when one goes quiet with folders still watched,
/// signalling the domain's working set makes the system launch it again.
/// When the extension stays alive this never fires.
@MainActor
final class ExtensionWatchdog {
    private let domains = DomainManager()
    private var lastWake: [String: Date] = [:]
    private var running = false

    /// A heartbeat older than this means the instance isn't running.
    private let staleAfter: TimeInterval = 45
    /// At most one wake per domain in this interval.
    private let minimumInterval: TimeInterval = 60

    func check(now: Date = Date()) {
        guard !running else { return }
        running = true
        Task {
            defer { running = false }
            let registered = (try? await domains.domains()) ?? []
            for domain in registered {
                let id = domain.identifier.rawValue
                guard let beat = SyncSharedState.heartbeat(domainID: id), beat.watchedFolders > 0,
                      now.timeIntervalSince(beat.aliveAt) > staleAfter,
                      lastWake[id].map({ now.timeIntervalSince($0) > minimumInterval }) ?? true else { continue }
                lastWake[id] = now
                let quiet = Int(now.timeIntervalSince(beat.aliveAt))
                MoorLog.app.notice(
                    "Waking the Finder extension for \(id, privacy: .public): quiet for \(quiet, privacy: .public)s with \(beat.watchedFolders, privacy: .public) folder(s) to watch"
                )
                await domains.signalWorkingSet(domainIdentifier: id)
            }
        }
    }
}
