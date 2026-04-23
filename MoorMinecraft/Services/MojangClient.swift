import Foundation
import MoorCore

/// Tiny Mojang API client used by the player-list editors to resolve
/// a typed username to its canonical Minecraft UUID. Without this the
/// Add-player flow would require the user to know a 32-character UUID
/// by heart, which is absurd.
///
/// We hit exactly one public, no-auth endpoint:
/// `GET https://api.mojang.com/users/profiles/minecraft/<username>`
///
/// The service returns `{"id": "32chars", "name": "canonicalName"}` on
/// hit, 404 on miss, 204 (or 404) on some outages. No rate-limit
/// header; Mojang is documented at ~60 req/min per IP. Interactive
/// single-user adds are nowhere near that.
public actor MojangClient {
    public struct Profile: Sendable, Equatable, Hashable {
        /// Canonical name (case-corrected by Mojang).
        public let name: String
        /// Dashed UUID format matching what vanilla writes to
        /// ops.json / whitelist.json (`8-4-4-4-12`).
        public let uuid: String
    }

    public enum LookupError: Error, Equatable, LocalizedError {
        case invalidUsername
        case notFound
        case networkError(String)
        case malformedResponse

        public var errorDescription: String? {
            switch self {
            case .invalidUsername:    return "Username contains characters that aren't valid."
            case .notFound:           return "No Minecraft account found for that username."
            case .networkError(let m): return "Network error: \(m)"
            case .malformedResponse:  return "Mojang returned a response we couldn't parse."
            }
        }
    }

    public static let defaultBaseURL = URL(string: "https://api.mojang.com/")!
    public static let defaultUserAgent = "Moor/0.1.0 (seapancakes1@gmail.com)"

    private let session: URLSession
    private let baseURL: URL
    private let userAgent: String

    public init(
        session: URLSession = .moorDefault,
        baseURL: URL = MojangClient.defaultBaseURL,
        userAgent: String = MojangClient.defaultUserAgent
    ) {
        self.session = session
        self.baseURL = baseURL
        self.userAgent = userAgent
    }

    /// Resolves a username to a profile. Throws on 404 (not found),
    /// network failure, or malformed payloads. Trims leading/trailing
    /// whitespace; rejects empty / clearly-invalid input before the
    /// network call to avoid burning rate limit on typos.
    public func lookup(username: String) async throws -> Profile {
        let cleaned = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidMinecraftUsername(cleaned) else { throw LookupError.invalidUsername }

        guard let url = URL(string: "users/profiles/minecraft/\(cleaned)", relativeTo: baseURL) else {
            throw LookupError.malformedResponse
        }
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw LookupError.networkError(String(describing: error))
        }
        guard let http = response as? HTTPURLResponse else {
            throw LookupError.malformedResponse
        }
        if http.statusCode == 404 || http.statusCode == 204 || data.isEmpty {
            throw LookupError.notFound
        }
        guard (200...299).contains(http.statusCode) else {
            throw LookupError.networkError("HTTP \(http.statusCode)")
        }
        do {
            let raw = try JSONDecoder().decode(RawProfile.self, from: data)
            return Profile(name: raw.name, uuid: Self.formatDashedUUID(raw.id))
        } catch {
            throw LookupError.malformedResponse
        }
    }

    // MARK: - Raw response

    private struct RawProfile: Decodable {
        let id: String
        let name: String
    }

    // MARK: - UUID formatting

    /// Mojang returns the UUID as a 32-char hex string without dashes
    /// (`069a79f444e94726a5befca90e38aaf5`). Minecraft's JSON files
    /// use the canonical dashed form (`069a79f4-44e9-4726-a5be-fca90e38aaf5`).
    /// Insert the dashes.
    static func formatDashedUUID(_ raw: String) -> String {
        let trimmed = raw.replacingOccurrences(of: "-", with: "")
        guard trimmed.count == 32 else { return raw }
        var out = ""
        for (index, char) in trimmed.enumerated() {
            if index == 8 || index == 12 || index == 16 || index == 20 { out.append("-") }
            out.append(char)
        }
        return out
    }

    /// Minecraft usernames: 3–16 chars, `[A-Za-z0-9_]`. Enforced
    /// server-side at registration but users type things that won't
    /// pass — reject before the API call.
    static func isValidMinecraftUsername(_ name: String) -> Bool {
        guard (3...16).contains(name.count) else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}
