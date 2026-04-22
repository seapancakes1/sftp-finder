import Foundation
import FileProvider

/// Translates MoorCore/Citadel errors into `NSFileProviderError` codes so Finder
/// surfaces human-understandable failure states (permission denied, host
/// unreachable, etc.) rather than opaque stack traces.
public enum FileProviderErrorMapper {
    public static func map(_ error: Error) -> NSError {
        if let nsError = error as NSError?, nsError.domain == NSFileProviderErrorDomain {
            return nsError
        }

        // SSH authentication / setup errors surface as Citadel/NIOSSHError types;
        // we can't rely on reading specific types cross-module, so fall back to
        // inspecting the message.
        let description = String(describing: error).lowercased()
        if description.contains("authentication") || description.contains("unauthorized") {
            return NSFileProviderError(.notAuthenticated) as NSError
        }
        if description.contains("permission") {
            return NSFileProviderError(.insufficientQuota) as NSError
        }
        if description.contains("no such file") || description.contains("nosuchfile") {
            return NSFileProviderError(.noSuchItem) as NSError
        }
        if description.contains("timeout") || description.contains("unreachable") || description.contains("refused") {
            return NSFileProviderError(.serverUnreachable) as NSError
        }
        return NSFileProviderError(.cannotSynchronize) as NSError
    }
}
