import Foundation

/// Moor registers its Finder location and its background agent at the path
/// it runs from, so it has to run from a folder that stays put. Opened
/// straight from the disk image, or from a copy Gatekeeper translocated
/// because it was never moved, the app asks to be moved and quits.
public enum LaunchLocation {
    /// True when `bundleURL` is inside a Gatekeeper translocation folder or
    /// on a read-only volume such as a mounted disk image.
    public static func needsMove(_ bundleURL: URL) -> Bool {
        if bundleURL.path.contains("/AppTranslocation/") { return true }
        let values = try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        return values?.volumeIsReadOnly == true
    }
}
