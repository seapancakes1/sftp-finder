import FileProvider
import Foundation
import MoorCore

/// Wakes File Provider extension instances the system ended while they
/// still had folders to keep fresh, and locks what they can't vouch for.
///
/// Remote changes reach Finder only through the extension's own polling,
/// which runs only while its process does, and the system ends an idle
/// extension within seconds. Each instance publishes a heartbeat every 5 s
/// saying when its next poll is due, and a last one when it's ended. Once
/// an instance isn't running and a poll is due, signalling the domain's
/// working set makes the system launch it again; it polls what's due and
/// stays up while it works.
///
/// The heartbeat also lists folders the extension can't vouch for (server
/// unreachable or needing a sign-in, polls overdue). Those are evicted
/// (`FinderLockPlanner`), so nothing stale can be opened: opening them
/// again lists or downloads them live, or explains why it can't.
@MainActor
final class ExtensionWatchdog {
    private let domains = DomainManager()
    private let evictor = FinderEvictor()
    private var lastWake: [String: Date] = [:]
    /// Per domain: when the current run of wake attempts began.
    private var wakingSince: [String: Date] = [:]
    /// Per "domain|identifier": when it was evicted in full. Kept while it's
    /// a target, so a lock is done once per episode.
    private var locked: [String: Date] = [:]
    /// Per "domain|identifier": don't retry an incomplete eviction before.
    private var retryAt: [String: Date] = [:]
    private var running = false
    private var evicting = false

    /// A heartbeat older than this means the instance isn't running (it
    /// was killed without saying so).
    private let staleAfter: TimeInterval = 20
    /// At most one wake per domain in this interval, in case a woken
    /// instance can't do its poll (and so reports it as still due).
    private let minimumInterval: TimeInterval = 20
    /// Wait before retrying an eviction that left items behind (waiting to
    /// upload, open in an app).
    private let retryInterval: TimeInterval = 60

    func check(now: Date = Date()) {
        guard !running else { return }
        running = true
        Task {
            defer { running = false }
            let registered = (try? await domains.domains()) ?? []
            var work: [(NSFileProviderDomain, String)] = []
            var wanted = Set<String>()
            for domain in registered {
                let id = domain.identifier.rawValue
                let beat = SyncSharedState.heartbeat(domainID: id)
                if let beat, !beat.hasEnded, now.timeIntervalSince(beat.aliveAt) <= staleAfter {
                    wakingSince[id] = nil
                }
                if let beat, beat.needsWake(at: now, staleAfter: staleAfter),
                   lastWake[id].map({ now.timeIntervalSince($0) > minimumInterval }) ?? true {
                    lastWake[id] = now
                    if wakingSince[id] == nil { wakingSince[id] = now }
                    let state = beat.hasEnded ? "ended" : "quiet for \(Int(now.timeIntervalSince(beat.aliveAt)))s"
                    MoorLog.app.notice(
                        "Waking the Finder extension for \(id, privacy: .public): \(state, privacy: .public), poll due, \(beat.watchedFolders, privacy: .public) folder(s) to watch"
                    )
                    await domains.signalWorkingSet(domainIdentifier: id)
                }
                let targets = FinderLockPlanner.targets(heartbeat: beat, wakingSince: wakingSince[id], at: now, staleAfter: staleAfter)
                for target in targets {
                    let key = id + "|" + target
                    wanted.insert(key)
                    guard locked[key] == nil, retryAt[key].map({ $0 <= now }) ?? true else { continue }
                    work.append((domain, target))
                }
            }
            // A target that's no longer one is unlocked: forget it, so a
            // later lock evicts again.
            locked = locked.filter { wanted.contains($0.key) }
            retryAt = retryAt.filter { wanted.contains($0.key) }
            if !work.isEmpty { startEvicting(work) }
        }
    }

    private func startEvicting(_ work: [(NSFileProviderDomain, String)]) {
        guard !evicting else { return }
        evicting = true
        let evictor = self.evictor
        Task {
            defer { evicting = false }
            for (domain, target) in work {
                let key = domain.identifier.rawValue + "|" + target
                MoorLog.app.notice("Locking \(target, privacy: .public) in \(domain.identifier.rawValue, privacy: .public): evicting downloads Moor can't vouch for")
                let complete = await evictor.evict(target, in: domain, deadline: Date().addingTimeInterval(120))
                if complete {
                    locked[key] = Date()
                    retryAt[key] = nil
                } else {
                    retryAt[key] = Date().addingTimeInterval(retryInterval)
                }
            }
        }
    }
}
