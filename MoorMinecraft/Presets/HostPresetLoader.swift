import Foundation
import MoorCore

enum HostPresetLoaderError: Error, Equatable {
    case resourceMissing
    case decodeFailed
}

/// Loads the bundled `MinecraftHostPresets.json` file from the MoorMinecraft
/// framework bundle and decodes it into `[ConnectionPreset]`.
///
/// JSON schema (array of objects):
/// ```
/// {
///   "id": "shockbyte",
///   "category": "Minecraft Hosting",
///   "name": "Shockbyte",
///   "defaultProtocol": "sftp",
///   "defaultPort": 2022,
///   "defaultRemotePath": "/",
///   "credentialHelpText": "Find your SFTP password in the Game Panel under Files → SFTP.",
///   "credentialHelpURL": "https://...",
///   "iconSystemName": "server.rack",
///   "verified": true
/// }
/// ```
///
/// Presets whose vendor docs are ambiguous at authoring time ship with
/// `"verified": false` and a TODO pointing at what needs confirming. The UI
/// is free to show these separately or suppress them.
public enum HostPresetLoader {
    static let resourceName = "MinecraftHostPresets"
    static let resourceExtension = "json"

    public static func load() throws -> [ConnectionPreset] {
        let bundle = Bundle(for: _BundleToken.self)
        guard let url = bundle.url(
            forResource: resourceName,
            withExtension: resourceExtension
        ) else {
            throw HostPresetLoaderError.resourceMissing
        }
        return try decode(contentsOf: url)
    }

    static func decode(contentsOf url: URL) throws -> [ConnectionPreset] {
        let data = try Data(contentsOf: url)
        return try decode(data: data)
    }

    static func decode(data: Data) throws -> [ConnectionPreset] {
        let decoder = JSONDecoder()
        do {
            let raw = try decoder.decode([RawPreset].self, from: data)
            return try raw.map { try $0.toPreset(providerID: MoorMinecraftPlugin.pluginID) }
        } catch {
            throw HostPresetLoaderError.decodeFailed
        }
    }

    private struct RawPreset: Decodable {
        let id: String
        let category: String
        let name: String
        let defaultProtocol: String
        let defaultPort: Int
        let defaultRemotePath: String?
        let credentialHelpText: String
        let credentialHelpURL: String?
        let iconSystemName: String
        let verified: Bool

        func toPreset(providerID: String) throws -> ConnectionPreset {
            guard let proto = NetworkProtocol(rawValue: defaultProtocol) else {
                throw HostPresetLoaderError.decodeFailed
            }
            let helpURL = credentialHelpURL.flatMap { URL(string: $0) }
            return ConnectionPreset(
                id: id,
                providerID: providerID,
                category: category,
                name: name,
                defaultProtocol: proto,
                defaultPort: defaultPort,
                defaultRemotePath: defaultRemotePath,
                credentialHelpText: credentialHelpText,
                credentialHelpURL: helpURL,
                iconSystemName: iconSystemName,
                verified: verified
            )
        }
    }
}

private final class _BundleToken {}
