import Foundation
import MoorCore

/// Orchestrates the client-only detection strategies described in the
/// spec §v1.3. Given a local `.jar`, runs the strategies in priority order
/// and returns the first `ClientModClassification` with a non-`.noSignal`
/// source. Falls back to `.unknown` when nothing classifies — callers should
/// treat that as "keep the jar, flag as uncertain" rather than "probably safe."
///
/// Strategies (highest confidence first):
///   1. SHA-1 match in the bundled curated DB
///   2. fabric.mod.json `environment` field
///   3. mods.toml / neoforge.mods.toml `side` field
///   4. Filename-prefix match in the bundled DB
///   5. Modrinth API `/version_file/{sha1}` lookup (network; skippable)
///
/// SHA-1 is computed once up-front and passed to both DB and API strategies
/// so large jars aren't re-hashed across the pipeline.
public actor ClientModDetector {
    private let database: ClientOnlyModsDatabase
    private let jarInspector: JarInspector
    private let modrinthClient: ModrinthClient?

    public init(
        database: ClientOnlyModsDatabase = .shared,
        jarInspector: JarInspector = JarInspector(),
        modrinthClient: ModrinthClient? = ModrinthClient()
    ) {
        self.database = database
        self.jarInspector = jarInspector
        self.modrinthClient = modrinthClient
    }

    /// Classify a local jar. `allowNetwork: false` disables Strategy 5 so a
    /// caller that already has authoritative env info (e.g. from a `.mrpack`
    /// manifest) doesn't waste an API round-trip.
    public func classify(jar url: URL, allowNetwork: Bool = true) async -> ClientModClassification {
        let sha1: String? = (try? HashVerifier.sha1Hex(of: url))
        let metadata: JarMetadata? = (try? jarInspector.inspect(jar: url))

        // 1. SHA-1 match in bundled DB.
        if let sha1, let entry = database.match(sha1: sha1) {
            return ClientModClassification(
                side: .clientOnly,
                source: .bundledDatabase(entry: entry, matchedBy: .sha1)
            )
        }

        // 2. Fabric metadata.
        if let metadata, metadata.loader == .fabric, let env = metadata.fabricEnvironment {
            switch env.lowercased() {
            case "client":
                return ClientModClassification(
                    side: .clientOnly,
                    source: .fabricMetadata(environment: env)
                )
            case "server", "*":
                return ClientModClassification(
                    side: .serverSafe,
                    source: .fabricMetadata(environment: env)
                )
            default:
                break
            }
        }

        // 3. Forge / NeoForge metadata.
        if let metadata,
           metadata.loader == .forge || metadata.loader == .neoforge,
           let side = metadata.forgeSide {
            switch side.uppercased() {
            case "CLIENT":
                return ClientModClassification(
                    side: .clientOnly,
                    source: .forgeMetadata(side: side)
                )
            case "SERVER", "BOTH":
                return ClientModClassification(
                    side: .serverSafe,
                    source: .forgeMetadata(side: side)
                )
            default:
                break
            }
        }

        // 4. Filename-prefix match in bundled DB.
        let filename = url.lastPathComponent
        if let entry = database.match(filename: filename) {
            return ClientModClassification(
                side: .clientOnly,
                source: .bundledDatabase(entry: entry, matchedBy: .filenamePrefix)
            )
        }

        // 5. Modrinth API SHA-1 lookup.
        if allowNetwork, let sha1, let modrinthClient {
            do {
                if let summary = try await modrinthClient.lookupVersionBySHA1(sha1) {
                    let side: ClientModClassification.Side
                    switch summary.serverSide.lowercased() {
                    case "unsupported": side = .clientOnly
                    case "required", "optional": side = .serverSafe
                    default: side = .unknown
                    }
                    if side != .unknown {
                        return ClientModClassification(
                            side: side,
                            source: .modrinthAPI(summary: summary)
                        )
                    }
                }
            } catch {
                MoorLog.minecraft.info(
                    "ClientModDetector: Modrinth lookup failed for \(sha1, privacy: .public) — \(String(describing: error), privacy: .public)"
                )
            }
        }

        return ClientModClassification(side: .unknown, source: .noSignal)
    }

    /// Hash-only classification: SHA-1 against bundled DB, filename-prefix
    /// against bundled DB, then Modrinth `/version_file/{sha1}` if
    /// `allowNetwork` is true. Used by the Scan Mods flow where we
    /// stream-hash remote jars without ever downloading them — we have no
    /// jar bytes to run fabric.mod.json / mods.toml inspection against, so
    /// those strategies are skipped.
    public func classifyByHash(
        sha1: String,
        filename: String,
        allowNetwork: Bool = true
    ) async -> ClientModClassification {
        // 1. SHA-1 in bundled DB.
        if let entry = database.match(sha1: sha1) {
            return ClientModClassification(
                side: .clientOnly,
                source: .bundledDatabase(entry: entry, matchedBy: .sha1)
            )
        }
        // 2. Filename prefix in bundled DB.
        if let entry = database.match(filename: filename) {
            return ClientModClassification(
                side: .clientOnly,
                source: .bundledDatabase(entry: entry, matchedBy: .filenamePrefix)
            )
        }
        // 3. Modrinth API. Same side-mapping rules the full detector uses.
        if allowNetwork, let modrinthClient {
            do {
                if let summary = try await modrinthClient.lookupVersionBySHA1(sha1) {
                    let side: ClientModClassification.Side
                    switch summary.serverSide.lowercased() {
                    case "unsupported": side = .clientOnly
                    case "required", "optional": side = .serverSafe
                    default: side = .unknown
                    }
                    if side != .unknown {
                        return ClientModClassification(
                            side: side,
                            source: .modrinthAPI(summary: summary)
                        )
                    }
                }
            } catch {
                MoorLog.minecraft.info(
                    "ClientModDetector.classifyByHash: Modrinth lookup failed for \(sha1, privacy: .public) — \(String(describing: error), privacy: .public)"
                )
            }
        }
        return ClientModClassification(side: .unknown, source: .noSignal)
    }

    /// Convenience for callers that already have a SHA-1 in hand (e.g.
    /// from a `.mrpack` manifest) and want the cheap DB-only classification
    /// without file I/O. Returns `.unknown`+`.noSignal` when not in DB.
    public nonisolated func classifyByDatabase(sha1: String, filename: String) -> ClientModClassification {
        if let entry = database.match(sha1: sha1) {
            return ClientModClassification(
                side: .clientOnly,
                source: .bundledDatabase(entry: entry, matchedBy: .sha1)
            )
        }
        if let entry = database.match(filename: filename) {
            return ClientModClassification(
                side: .clientOnly,
                source: .bundledDatabase(entry: entry, matchedBy: .filenamePrefix)
            )
        }
        return ClientModClassification(side: .unknown, source: .noSignal)
    }
}
