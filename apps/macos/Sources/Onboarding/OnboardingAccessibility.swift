import Foundation
import SwiftUI

/// VoiceOver labels, values and announcements for the first-launch window.
/// Pure, so the checks verify them without a window.
public enum OnboardingAccessibility {
    public static let progressLabel = "Setup progress"
    public static let skipHint = "Closes setup. Everything is in Settings."
    /// Esc skips setup from any step; Return is Continue, then Done.
    public static let skipShortcut = KeyboardShortcut.cancelAction
    public static let primaryShortcut = KeyboardShortcut.defaultAction

    /// The heading for each step, shown and announced.
    public static func headline(for step: OnboardingStep) -> String {
        switch step {
        case .welcome: return "Welcome to Flash"
        case .permissions: return "Give Flash its senses"
        case .brain: return "Choose a brain"
        case .tryIt: return "Try it"
        }
    }

    public static func progressValue(for step: OnboardingStep) -> String {
        "Step \(step.number) of \(OnboardingStep.count)"
    }

    /// Read out when Continue or Back changes the step.
    public static func stepAnnouncement(for step: OnboardingStep) -> String {
        "\(progressValue(for: step)): \(headline(for: step))"
    }

    /// The visible text keeps the modifier glyphs; VoiceOver hears words.
    public static func spoken(_ text: String) -> String {
        text.replacingOccurrences(of: "⌃⌥", with: "Control and Option")
    }
}
