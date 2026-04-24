import Foundation

/// Compiles a regex that the caller asserts is valid at compile time
/// (hardcoded literal patterns, not user input). Replaces bare `try!
/// NSRegularExpression(pattern:)` at module-load time.
///
/// - In **debug builds**, invalid patterns trip `assertionFailure` so a
///   developer typo surfaces immediately during development or CI.
/// - In **release builds**, invalid patterns log + fall back to a regex
///   that only matches the empty string. Whatever feature relies on the
///   regex becomes a no-op (silently "matches nothing") rather than
///   crashing the user's app on launch.
///
/// This trade-off is correct for patterns that live in `static let`
/// initializers — the unsafe path is reached only when code changes
/// *after* build succeeds, which is already caught by tests. The
/// non-crash fallback exists solely so an edge-case pattern issue in
/// release (e.g. cross-locale regex behavior difference) degrades
/// gracefully rather than fatally.
public enum StaticRegex {
    public static func compile(
        _ pattern: String,
        options: NSRegularExpression.Options = [],
        file: StaticString = #fileID,
        line: UInt = #line
    ) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            assertionFailure(
                "StaticRegex: pattern '\(pattern)' failed at \(file):\(line): \(error)"
            )
            return emptyFallback
        }
    }

    /// Matches only the empty string. Trivially valid pattern; this
    /// init cannot throw for the empty literal. `try!` is acceptable
    /// here precisely because there's no developer input to typo —
    /// callers use `compile(_:)` for their real patterns.
    private static let emptyFallback: NSRegularExpression = {
        // swiftlint:disable:next force_try — empty pattern is trivially valid
        try! NSRegularExpression(pattern: "", options: [])
    }()
}
