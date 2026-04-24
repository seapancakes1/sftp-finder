import Foundation
import MoorCore

/// Project-summary-shaped response from `/v2/version_file/{hash}`. Modrinth
/// returns a Version object; we fetch the Project too for `server_side` /
/// `client_side`, and project/slug/title fields.
public struct ProjectSummary: Sendable, Hashable {
    public let projectID: String
    public let slug: String?
    public let title: String?
    /// One of `"required"`, `"optional"`, `"unsupported"`, `"unknown"`.
    public let serverSide: String
    public let clientSide: String
    public let versionID: String
    /// Minecraft versions this specific Modrinth version declares support
    /// for, e.g. `["1.20", "1.20.1", "1.20.2"]`. Empty when unknown.
    public let gameVersions: [String]
    /// Loaders this specific Modrinth version targets, canonical-cased:
    /// `["fabric"]`, `["forge", "neoforge"]`, `["quilt", "fabric"]`, etc.
    public let loaders: [String]

    public init(
        projectID: String,
        slug: String?,
        title: String?,
        serverSide: String,
        clientSide: String,
        versionID: String,
        gameVersions: [String] = [],
        loaders: [String] = []
    ) {
        self.projectID = projectID
        self.slug = slug
        self.title = title
        self.serverSide = serverSide
        self.clientSide = clientSide
        self.versionID = versionID
        self.gameVersions = gameVersions
        self.loaders = loaders
    }
}

public enum ModrinthClientError: Error {
    case invalidResponse
    case httpStatus(Int)
    case decodeFailed(String)
}

/// Thin Modrinth v2 client for the endpoints M4 + M5 need. Actor so the
/// rate-limiting state (next-allowed timestamp) stays consistent across
/// concurrent callers. Honors `Retry-After` on 429 responses.
public actor ModrinthClient {
    public static let baseURL = URL(string: "https://api.modrinth.com/v2/")!
    public static let defaultUserAgent = "Moor/0.1.0 (seapancakes1@gmail.com)"
    /// Upper bound on how long a 429 response can stall the scan. Modrinth
    /// in practice returns 1–10s; anything larger suggests a misbehaving
    /// mirror or a hostile proxy.
    static let maxRetryAfterSeconds: Double = 60

    private let session: URLSession
    private let userAgent: String
    /// Absolute time before which any new outbound request must wait. Bumped
    /// when the server responds with 429 + `Retry-After`.
    private var nextAllowedAt: Date = .distantPast

    public init(session: URLSession = .moorDefault, userAgent: String = ModrinthClient.defaultUserAgent) {
        self.session = session
        self.userAgent = userAgent
    }

    // MARK: - Public endpoints

    /// GET `/v2/version_file/{sha1}?algorithm=sha1`.
    /// Returns the matching Version + its Project, or nil if the hash isn't
    /// in Modrinth's index (404 → nil).
    public func lookupVersionBySHA1(_ hex: String) async throws -> ProjectSummary? {
        let lower = hex.lowercased()
        guard let url = URL(string: "version_file/\(lower)?algorithm=sha1", relativeTo: Self.baseURL) else {
            throw ModrinthClientError.invalidResponse
        }
        guard let version: VersionResponse = try await getOrNil(url: url) else { return nil }
        let project = try await getProject(projectID: version.projectID)
        return ProjectSummary(
            projectID: version.projectID,
            slug: project?.slug,
            title: project?.title,
            serverSide: project?.serverSide ?? "unknown",
            clientSide: project?.clientSide ?? "unknown",
            versionID: version.id,
            gameVersions: version.gameVersions,
            loaders: version.loaders
        )
    }

    /// GET `/v2/project/{id}`.
    public func getProject(projectID: String) async throws -> ProjectResponse? {
        guard let url = URL(string: "project/\(projectID)", relativeTo: Self.baseURL) else {
            throw ModrinthClientError.invalidResponse
        }
        return try await getOrNil(url: url)
    }

    /// GET `/v2/search?...`. Paginated via `offset`/`limit`; caller loops.
    public func search(
        facets: [[String]],
        index: String = "downloads",
        offset: Int = 0,
        limit: Int = 100
    ) async throws -> SearchResponse {
        let facetsJSON = try JSONSerialization.data(withJSONObject: facets)
        let facetsString = String(data: facetsJSON, encoding: .utf8) ?? "[]"
        var components = URLComponents(url: Self.baseURL.appendingPathComponent("search"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "facets", value: facetsString),
            URLQueryItem(name: "index", value: index),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        guard let url = components?.url else { throw ModrinthClientError.invalidResponse }
        let response: SearchResponse = try await get(url: url)
        return response
    }

    /// GET `/v2/project/{id}/version`. Full version list for a project.
    public func getProjectVersions(projectID: String) async throws -> [VersionResponse] {
        guard let url = URL(string: "project/\(projectID)/version", relativeTo: Self.baseURL) else {
            throw ModrinthClientError.invalidResponse
        }
        return try await get(url: url)
    }

    // MARK: - HTTP plumbing

    /// GET that throws on non-2xx and decodes JSON body.
    private func get<T: Decodable>(url: URL) async throws -> T {
        let (data, http) = try await performRequest(url: url)
        guard (200...299).contains(http.statusCode) else {
            throw ModrinthClientError.httpStatus(http.statusCode)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ModrinthClientError.decodeFailed(String(describing: error))
        }
    }

    /// GET that returns nil on 404, throws on other non-2xx, decodes on 2xx.
    private func getOrNil<T: Decodable>(url: URL) async throws -> T? {
        let (data, http) = try await performRequest(url: url)
        if http.statusCode == 404 { return nil }
        guard (200...299).contains(http.statusCode) else {
            throw ModrinthClientError.httpStatus(http.statusCode)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ModrinthClientError.decodeFailed(String(describing: error))
        }
    }

    /// One-shot request with rate-limit cooperation. Waits out `Retry-After`
    /// once on 429 before giving up.
    private func performRequest(url: URL) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0..<2 {
            let now = Date()
            if now < nextAllowedAt {
                let wait = nextAllowedAt.timeIntervalSince(now)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw ModrinthClientError.invalidResponse
            }
            if http.statusCode == 429, attempt == 0 {
                // Cap Retry-After to 60s so a hostile or misconfigured
                // server can't pin the scan for hours with `Retry-After:
                // 86400`. A missing/unparseable header falls back to 2s.
                let parsed = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 2.0
                let retryAfter = max(0, min(parsed, Self.maxRetryAfterSeconds))
                nextAllowedAt = Date().addingTimeInterval(retryAfter)
                continue
            }
            return (data, http)
        }
        throw ModrinthClientError.httpStatus(429)
    }
}

// MARK: - Response models

public extension ModrinthClient {
    /// Minimal subset of `/v2/project/{id}`.
    struct ProjectResponse: Decodable, Sendable, Hashable {
        public let id: String
        public let slug: String?
        public let title: String?
        /// `"required"` | `"optional"` | `"unsupported"` | `"unknown"`.
        public let serverSide: String
        public let clientSide: String

        enum CodingKeys: String, CodingKey {
            case id, slug, title
            case serverSide = "server_side"
            case clientSide = "client_side"
        }
    }

    /// Minimal subset of `/v2/version/{id}` / `/v2/version_file/{hash}`.
    struct VersionResponse: Decodable, Sendable, Hashable {
        public let id: String
        public let projectID: String
        public let gameVersions: [String]
        public let loaders: [String]
        public let files: [VersionFile]
        /// Human-readable version name, e.g. `"Sodium 0.5.9 for 1.20.4"`.
        /// Missing on some older projects.
        public let name: String?
        /// Short version tag like `"0.5.9"`. What most mod authors set;
        /// more concise than `name` for UI pills.
        public let versionNumber: String?
        /// ISO-8601 timestamp (string; decode lazily since Modrinth's
        /// format can include fractional seconds). Sort descending for
        /// "latest version" picks.
        public let datePublished: String?

        enum CodingKeys: String, CodingKey {
            case id
            case projectID = "project_id"
            case gameVersions = "game_versions"
            case loaders
            case files
            case name
            case versionNumber = "version_number"
            case datePublished = "date_published"
        }

        public struct VersionFile: Decodable, Sendable, Hashable {
            public let hashes: Hashes
            public let filename: String
            public let size: Int
            /// Modrinth CDN URL for downloading this specific version
            /// file. Present on `/v2/project/{id}/version` responses;
            /// used by Scan Mods to perform updates in place.
            public let url: String
            public struct Hashes: Decodable, Sendable, Hashable {
                public let sha1: String
                public let sha512: String?
            }
        }
    }

    /// Minimal subset of `/v2/search`.
    struct SearchResponse: Decodable, Sendable, Hashable {
        public let hits: [Hit]
        public let offset: Int
        public let limit: Int
        public let totalHits: Int

        enum CodingKeys: String, CodingKey {
            case hits, offset, limit
            case totalHits = "total_hits"
        }

        public struct Hit: Decodable, Sendable, Hashable {
            public let projectID: String
            public let slug: String
            public let title: String
            public let serverSide: String
            public let clientSide: String
            public let downloads: Int

            enum CodingKeys: String, CodingKey {
                case projectID = "project_id"
                case slug, title, downloads
                case serverSide = "server_side"
                case clientSide = "client_side"
            }
        }
    }
}
