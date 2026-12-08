import Foundation
import MoorCore

/// Wakes File Provider extension instances the system ended while they
/// still had folders to keep fresh.
///
/// Remote changes reach Finder only through the extension's own polling,
/// which runs only while its process does, and the system ends an idle
/// extension within seconds. Each instance publishes a heartbeat every 5 s
/// saying when its next poll is due, and a last one when it's ended. Once
/// an instance isn't running and a poll is due, signalling the domain's
/// working set makes the system launch it again; it polls what's due and
/// stays up while it works.
@MainActor
final class ExtensionWatchdog {
    private let domains = DomainManager()
    private var lastWake: [String: Date] = [:]
    private var running = false

    /// A heartbeat older than this means the instance isn't running (it
    /// was killed without saying so).
    private let staleAfter: TimeInterval = 20
    /// At most one wake per domain in this interval, in case a woken
    /// instance can't do its poll (and so reports it as still due).
    private let minimumInterval: TimeInterval = 20

    func check(now: Date = Date()) {
        guard !running else { return }
        running = true
        Task {
            defer { running = false }
            let registered = (try? await domains.domains()) ?? []
            for domain in registered {
                let id = domain.identifier.rawValue
                guard let beat = SyncSharedState.heartbeat(domainID: id),
                      beat.needsWake(at: now, staleAfter: staleAfter),
                      lastWake[id].map({ now.timeIntervalSince($0) > minimumInterval }) ?? true else { continue }
                lastWake[id] = now
                let state = beat.hasEnded ? "ended" : "quiet for \(Int(now.timeIntervalSince(beat.aliveAt)))s"
                MoorLog.app.notice(
                    "Waking the Finder extension for \(id, privacy: .public): \(state, privacy: .public), poll due, \(beat.watchedFolders, privacy: .public) folder(s) to watch"
                )
                await domains.signalWorkingSet(domainIdentifier: id)
            }
        }
    }
}
