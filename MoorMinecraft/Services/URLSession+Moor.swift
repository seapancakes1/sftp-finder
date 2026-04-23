import Foundation

extension URLSession {
    /// Configured URLSession for Moor's outbound HTTP. Shared for the
    /// process. Features:
    /// - In-memory + on-disk URLCache sized for typical Modrinth response
    ///   bodies (tens of KB each). 1-hour effective TTL via per-request
    ///   cache-control headers once ModrinthClient passes them.
    /// - Reasonable timeouts (15s connect, 30s full request) so a slow
    ///   Modrinth CDN doesn't stall UI-initiated flows indefinitely.
    public static let moorDefault: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(
            memoryCapacity: 4 * 1024 * 1024,         // 4 MB in-memory
            diskCapacity: 64 * 1024 * 1024,          // 64 MB on-disk
            diskPath: "moor-url-cache"
        )
        config.requestCachePolicy = .useProtocolCachePolicy
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()
}
