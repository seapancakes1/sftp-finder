import Foundation

/// Decides when to tell the user, with a notification, that a server went
/// offline, needs a sign-in, or came back. Pure: the caller supplies the
/// statuses the extension published and remembers `Record` between calls
/// (the app and its background agent share one through the App Group, so
/// neither repeats what the other already said).
///
/// Rules:
/// - Offline: only after it has lasted `offlineDelay`, so a blip or a
///   restart doesn't notify. Once per offline episode.
/// - Sign-in needed: at once (nothing gets better on its own), once per
///   episode.
/// - Back online: only if the user was told it was offline.
public enum ServerAlerts {
    public static let offlineDelay: TimeInterval = 120

    public struct Server: Sendable {
        public var id: UUID
        public var name: String
        public var host: String
        public var status: ServerSyncStatus?

        public init(id: UUID, name: String, host: String, status: ServerSyncStatus?) {
            self.id = id
            self.name = name
            self.host = host
            self.status = status
        }
    }

    public struct Alert: Equatable, Sendable {
        public enum Kind: String, Sendable { case offline, signIn, backOnline }
        public var kind: Kind
        public var serverID: UUID
        public var title: String
        public var body: String
    }

    /// What was last announced for each server.
    public struct Record: Codable, Equatable, Sendable {
        public enum Announced: String, Codable, Sendable { case offline, signIn }
        public var announced: [UUID: Announced] = [:]
        public init() {}
    }

    public static func evaluate(_ servers: [Server], record: Record, now: Date) -> (alerts: [Alert], record: Record) {
        var record = record
        var alerts: [Alert] = []
        let known = Set(servers.map(\.id))
        record.announced = record.announced.filter { known.contains($0.key) }
        for server in servers {
            guard let status = server.status else { continue }
            let announced = record.announced[server.id]
            switch status.health {
            case .offline:
                guard announced != .offline, now.timeIntervalSince(status.updatedAt) >= offlineDelay else { continue }
                record.announced[server.id] = .offline
                alerts.append(Alert(
                    kind: .offline, serverID: server.id,
                    title: "\(server.name) is offline",
                    body: "Moor can't reach \(server.host). Changes you make stay on this Mac and upload when it's back."))
            case .signInProblem:
                guard announced != .signIn else { continue }
                record.announced[server.id] = .signIn
                alerts.append(Alert(
                    kind: .signIn, serverID: server.id,
                    title: "Sign in to \(server.name)",
                    body: "The server stopped accepting Moor's sign-in. Control-click its folder in Finder and choose Sign In."))
            case .connected:
                guard let announced else { continue }
                record.announced[server.id] = nil
                if announced == .offline {
                    alerts.append(Alert(
                        kind: .backOnline, serverID: server.id,
                        title: "\(server.name) is back online",
                        body: "Changes made while it was offline are uploading now."))
                }
            case .unknown:
                continue
            }
        }
        return (alerts, record)
    }

    // MARK: - Shared record

    private static let recordKey = "moor.alerts.record"

    public static func loadRecord(defaults: UserDefaults = AppGroup.defaults) -> Record {
        guard let data = defaults.data(forKey: recordKey),
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return Record() }
        return record
    }

    public static func saveRecord(_ record: Record, defaults: UserDefaults = AppGroup.defaults) {
        if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: recordKey) }
    }
}
