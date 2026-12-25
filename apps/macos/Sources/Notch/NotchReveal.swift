import Design
import Foundation

/// Timing of the one-time welcome reveal: the notch opens to its compact
/// listening state and settles back to idle. With Reduce Motion the notch
/// cross-fades in place, so the hold is shorter and uses the cross-fade
/// tokens instead of the springs.
public struct NotchRevealPlan: Equatable, Sendable {
    public let reduceMotion: Bool
    /// Time from showing the compact notch to starting to close back into it.
    public let duration: TimeInterval

    public static let normal = NotchRevealPlan(
        reduceMotion: false,
        duration: Tokens.Notch.morphDuration
            + Tokens.Notch.contentDelay
            + Tokens.Notch.morphDuration
    )

    public static let reduced = NotchRevealPlan(
        reduceMotion: true,
        duration: Tokens.Notch.crossFade
            + Tokens.Notch.contentDelay
            + Tokens.Notch.crossFade
    )

    public init(reduceMotion: Bool) {
        self = reduceMotion ? .reduced : .normal
    }

    private init(reduceMotion: Bool, duration: TimeInterval) {
        self.reduceMotion = reduceMotion
        self.duration = duration
    }
}
