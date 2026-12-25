import Foundation

/// P1.3 adds voice checks here (pure parsers on recorded streams only).
@MainActor
enum VoiceChecks {
    static func register(in registry: CheckRegistry) {}
}
