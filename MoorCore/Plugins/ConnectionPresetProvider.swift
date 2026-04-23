import Foundation

/// Plugin contract for contributing Add-Connection presets.
public protocol ConnectionPresetProvider: MoorPlugin {
    /// All presets the plugin currently offers. Called on the main actor when
    /// the user opens the preset picker; implementations should return quickly
    /// and avoid I/O (load & cache at init time instead).
    func presets() -> [ConnectionPreset]
}
