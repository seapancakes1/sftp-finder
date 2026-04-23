import Foundation

/// Partial decoding of `fabric.mod.json` — only the fields we use for
/// client/server classification and mod-id reporting. Fabric's full spec has
/// many more fields; ignoring them is intentional.
struct FabricModManifest: Decodable, Sendable, Hashable {
    let schemaVersion: Int?
    let id: String?
    let version: String?
    /// `"client"` | `"server"` | `"*"`. Missing when the author didn't set it
    /// — per spec that means `"*"` but we keep it optional so we can tell
    /// "not specified" apart from "explicitly unspecified."
    let environment: String?

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, version, environment
    }
}
