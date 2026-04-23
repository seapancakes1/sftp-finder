import Foundation

public enum MRPackError: Error, Equatable {
    /// A path inside the .mrpack is unsafe — contains `..`, is absolute, or
    /// has a Windows drive-letter prefix. Treated as hard failure on decode
    /// to keep a malformed or malicious pack from writing outside its
    /// intended install root.
    case unsafePath(String)
    /// The `modrinth.index.json` entry is missing from the zip.
    case indexMissing
    /// The zip couldn't be opened or an entry couldn't be extracted.
    case readFailed(String)
    /// A required `downloads` URL list is empty, so the file has no direct
    /// source — can't install without Modrinth API fallback (reserved for M4+).
    case missingDownloadURL(path: String)
    /// SHA512 of the downloaded bytes didn't match the hash in the index.
    case hashMismatch(path: String)
    /// HTTP download failed or returned a non-2xx status.
    case downloadFailed(path: String, message: String)
    /// `formatVersion` in `modrinth.index.json` isn't one we support.
    case unsupportedFormatVersion(Int)
    /// `game` isn't "minecraft".
    case unsupportedGame(String)
}
