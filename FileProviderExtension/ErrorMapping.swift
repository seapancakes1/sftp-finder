import FileProvider
import MoorCore

/// Turns engine errors into the errors File Provider expects. The code
/// chosen decides what the system does next, per
/// NSFileProviderReplicatedExtension.h and NSFileProviderError.h:
/// - `serverUnreachable` / `notAuthenticated`: back off until
///   `signalErrorResolved`, which the engine triggers on reconnect.
/// - `deletionRejected`: re-create the item locally.
/// - `excludedFromSync`: keep the item on this Mac, unsynced.
/// - `syncAnchorExpired`: re-enumerate the working set from scratch.
/// - `NSUserCancelledError`: the operation was cancelled.
/// - anything else: Cocoa `NSXPCConnectionReplyInvalid` carrying the
///   underlying error, as the header prescribes.
enum ErrorMapping {
    static func nsError(_ error: Error) -> NSError {
        let sync = (error as? SyncError) ?? .other(String(describing: error))
        switch sync {
        case .noSuchItem:
            return NSFileProviderError(.noSuchItem) as NSError
        case .filenameCollision:
            return NSFileProviderError(.filenameCollision) as NSError
        case .directoryNotEmpty:
            return NSFileProviderError(.directoryNotEmpty) as NSError
        case .deletionRejected(let reason):
            return fileProviderError(.deletionRejected, message: reason)
        case .excludedFromSync:
            return NSFileProviderError(.excludedFromSync) as NSError
        case .serverUnreachable(let message):
            return fileProviderError(.serverUnreachable, message: message)
        case .notAuthenticated(let message):
            return fileProviderError(.notAuthenticated, message: message)
        case .permissionDenied(let path):
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
                           userInfo: [NSLocalizedDescriptionKey: "The server denied access to \(path)."])
        case .noSpace(let path):
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError,
                           userInfo: [NSLocalizedDescriptionKey: "The server is out of space (\(path))."])
        case .syncAnchorExpired:
            return NSFileProviderError(.syncAnchorExpired) as NSError
        case .cancelled:
            return NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        case .unsupported(let message):
            return NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError,
                           userInfo: [NSLocalizedDescriptionKey: message])
        case .other(let message):
            let underlying = NSError(domain: "io.moor.Moor.sync", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            return NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionReplyInvalid,
                           userInfo: [NSUnderlyingErrorKey: underlying, NSLocalizedDescriptionKey: message])
        }
    }

    private static func fileProviderError(_ code: NSFileProviderError.Code, message: String?) -> NSError {
        var userInfo: [String: Any] = [:]
        if let message { userInfo[NSLocalizedDescriptionKey] = message }
        return NSError(domain: NSFileProviderErrorDomain, code: code.rawValue, userInfo: userInfo)
    }
}
