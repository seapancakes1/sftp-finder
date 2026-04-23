import Foundation

/// A pre-filled template for the Add Connection form. Plugins publish these
/// via `ConnectionPresetProvider`; the Add Connection UI presents them to the
/// user as a searchable grid and applies the chosen preset to the form.
///
/// Presets cover *non-secret* connection hints only — protocol, port, default
/// path, help text. They never include a host, username, or credentials.
public struct ConnectionPreset: Hashable, Sendable, Identifiable {
    public let id: String
    /// ID of the plugin that published this preset. Used for attribution in UI
    /// and to route "report incorrect preset" feedback back to the right owner.
    public let providerID: String
    public let category: String
    public let name: String
    public let defaultProtocol: NetworkProtocol
    public let defaultPort: Int
    public let defaultRemotePath: String?
    public let credentialHelpText: String
    public let credentialHelpURL: URL?
    /// SF Symbol name for the preset tile. Plugins should prefer SF Symbols
    /// over bundled artwork to sidestep trademark concerns.
    public let iconSystemName: String
    /// `false` when the preset ships as a placeholder (docs unverified at
    /// preset-authoring time). The picker may surface these separately or hide
    /// them entirely depending on the UI surface.
    public let verified: Bool

    public init(
        id: String,
        providerID: String,
        category: String,
        name: String,
        defaultProtocol: NetworkProtocol,
        defaultPort: Int,
        defaultRemotePath: String? = nil,
        credentialHelpText: String,
        credentialHelpURL: URL? = nil,
        iconSystemName: String,
        verified: Bool
    ) {
        self.id = id
        self.providerID = providerID
        self.category = category
        self.name = name
        self.defaultProtocol = defaultProtocol
        self.defaultPort = defaultPort
        self.defaultRemotePath = defaultRemotePath
        self.credentialHelpText = credentialHelpText
        self.credentialHelpURL = credentialHelpURL
        self.iconSystemName = iconSystemName
        self.verified = verified
    }
}
