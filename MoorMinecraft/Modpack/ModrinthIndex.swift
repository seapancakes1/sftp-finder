import Foundation

/// Decoded `modrinth.index.json` from a `.mrpack` archive. Rejects malformed
/// or unsafe packs at decode time:
/// - `formatVersion` must be 1 (the only version Modrinth currently ships)
/// - `game` must be "minecraft"
/// - every file entry's `path` must satisfy `PathSanitizer`
public struct ModrinthIndex: Codable, Equatable, Sendable {
    public let formatVersion: Int
    public let game: String
    public let versionId: String
    public let name: String
    public let summary: String?
    public let files: [FileEntry]
    public let dependencies: [String: String]

    public struct FileEntry: Codable, Equatable, Sendable {
        public let path: String
        public let hashes: Hashes
        public let env: Environment?
        public let downloads: [URL]
        public let fileSize: Int64

        public struct Hashes: Codable, Equatable, Sendable {
            public let sha1: String
            public let sha512: String
        }

        public struct Environment: Codable, Equatable, Sendable {
            public let client: Support?
            public let server: Support?

            public enum Support: String, Codable, Equatable, Sendable {
                case required
                case optional
                case unsupported
            }
        }

        /// Whether the Moor installer should push this file to the server.
        /// Per spec: install when `env.server` is missing, `"required"`, or
        /// `"optional"`. Skip when `"unsupported"`.
        public var shouldInstallOnServer: Bool {
            switch env?.server {
            case .some(.unsupported): return false
            case .some(.required), .some(.optional), .none: return true
            }
        }
    }

    // MARK: - Loader & MC version derivations

    public enum Loader: String, Sendable, Equatable {
        case fabric
        case forge
        case neoforge
        case quilt
    }

    /// Picks the first declared loader from `dependencies`. Precedence
    /// matches how Modrinth packs typically ship: modpacks declare exactly
    /// one loader key, so order only matters for oddly-authored packs.
    public var loader: Loader? {
        if dependencies["neoforge"] != nil { return .neoforge }
        if dependencies["forge"] != nil { return .forge }
        if dependencies["fabric-loader"] != nil { return .fabric }
        if dependencies["quilt-loader"] != nil { return .quilt }
        return nil
    }

    public var loaderVersion: String? {
        switch loader {
        case .neoforge: return dependencies["neoforge"]
        case .forge: return dependencies["forge"]
        case .fabric: return dependencies["fabric-loader"]
        case .quilt: return dependencies["quilt-loader"]
        case .none: return nil
        }
    }

    public var minecraftVersion: String? {
        dependencies["minecraft"]
    }

    // MARK: - Validation on decode

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let formatVersion = try container.decode(Int.self, forKey: .formatVersion)
        guard formatVersion == 1 else {
            throw MRPackError.unsupportedFormatVersion(formatVersion)
        }
        let game = try container.decode(String.self, forKey: .game)
        guard game == "minecraft" else {
            throw MRPackError.unsupportedGame(game)
        }

        let rawFiles = try container.decode([FileEntry].self, forKey: .files)
        for file in rawFiles {
            _ = try PathSanitizer.sanitize(file.path)
        }

        self.formatVersion = formatVersion
        self.game = game
        self.versionId = try container.decode(String.self, forKey: .versionId)
        self.name = try container.decode(String.self, forKey: .name)
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary)
        self.files = rawFiles
        self.dependencies = try container.decode([String: String].self, forKey: .dependencies)
    }

    /// Memberwise init for test construction (bypasses schema validation).
    public init(
        formatVersion: Int,
        game: String,
        versionId: String,
        name: String,
        summary: String?,
        files: [FileEntry],
        dependencies: [String: String]
    ) {
        self.formatVersion = formatVersion
        self.game = game
        self.versionId = versionId
        self.name = name
        self.summary = summary
        self.files = files
        self.dependencies = dependencies
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion, game, versionId, name, summary, files, dependencies
    }
}

