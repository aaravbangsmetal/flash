import Foundation
import os

/// Flash's unified-log channels: the bundle identifier is the subsystem and
/// each area has its own category, so one run can be read with
/// `/usr/bin/log show --predicate 'subsystem == "<bundle id>"'`.
///
/// Logs carry IDs, states, error codes and timings only (AGENTS.md rule 6).
/// Never interpolate what the user said or typed, screen text, model output or
/// a key. Mark only codes, states and numbers `privacy: .public`.
public enum FlashLog {
    /// The running bundle's identifier. `flash-app-test` and `swift run` have
    /// none, so they log under the release identifier.
    public static let subsystem = Bundle.main.bundleIdentifier ?? "io.github.aaravbangsmetal.flash"

    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let session = Logger(subsystem: subsystem, category: "session")
    public static let permissions = Logger(subsystem: subsystem, category: "permissions")
    public static let voice = Logger(subsystem: subsystem, category: "voice")
    public static let speech = Logger(subsystem: subsystem, category: "speech")
    public static let core = Logger(subsystem: subsystem, category: "core")
    public static let tools = Logger(subsystem: subsystem, category: "tools")

    /// Milliseconds since `start`, for timing lines.
    public static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        let parts = elapsed.components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}
