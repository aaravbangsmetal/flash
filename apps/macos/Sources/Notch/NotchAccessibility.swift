import Design
import Foundation
import Shared
import SwiftUI

/// VoiceOver labels, values, hints, shortcut contracts and announcements for
/// the notch, its states, steps, answers and the confirmation card. Pure, so
/// the checks verify them without a window or VoiceOver.
public enum NotchAccessibility {
    /// The band's label when a question is in the card.
    public static let confirmBandLabel = "Flash is asking"
    /// The steps section's container label.
    public static let stepsLabel = "Steps"
    public static let stopLabel = "Stop"
    public static let stopHint = "Stops Flash and ends the session. Escape twice does the same."
    public static let confirmCaption = "Flash asks before this kind of step."
    public static let denyHint = "Does not run this step. Escape does the same."
    public static let allowHint = "Runs this step. Command-Return does the same."

    /// The confirmation shortcuts from docs/behaviour.md › Asking first.
    public static let confirmDenyShortcut = KeyboardShortcut(.escape, modifiers: [])
    public static let confirmAllowShortcut = KeyboardShortcut(.return, modifiers: .command)

    /// The request is the card's title; VoiceOver hears it as the request so
    /// the title, steps and answer read as one structure.
    public static func titleLabel(_ title: String, placeholder: Bool) -> String {
        placeholder ? title : "Request: \(title)"
    }

    public static func answerLabel(_ answer: String) -> String {
        "Answer: \(answer)"
    }

    /// The readable status of one step, spoken after its label.
    public static func stepStatusLabel(_ status: StepStatus) -> String {
        switch status {
        case .running: "Running"
        case .done: "Done"
        case .failed: "Failed"
        }
    }

    public static func stepAnnouncement(label: String, status: StepStatus) -> String {
        switch status {
        case .running: "Working: \(label)"
        case .done: "Done: \(label)"
        case .failed: "Failed: \(label)"
        }
    }

    /// What VoiceOver hears when the core moves the notch to another state.
    /// Identical states say nothing.
    public static func stateAnnouncement(
        from previous: SessionState,
        to state: SessionState
    ) -> String? {
        guard previous != state else { return nil }
        switch state {
        case .idle: return "Flash stopped"
        case .listening: return NotchIndicator.listening.accessibilityLabel
        case .thinking: return NotchIndicator.thinking.accessibilityLabel
        case .acting: return NotchIndicator.acting.accessibilityLabel
        case .speaking: return NotchIndicator.speaking.accessibilityLabel
        }
    }

    public static func confirmAnnouncement(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Flash is asking. Allow or Deny." }
        return "Flash is asking: \(trimmed). Allow or Deny."
    }

    /// A finished answer is announced only when Flash isn't already speaking
    /// it aloud, so voice output and VoiceOver never say it twice.
    public static func answerAnnouncement(
        _ text: String,
        speakAnswers: Bool,
        answerWith: AnswerWith
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if speakAnswers, answerWith != .screen { return nil }
        return "Flash says: \(trimmed)"
    }

    public static func muteAnnouncement(muted: Bool) -> String {
        muted ? "Microphone muted" : "Microphone on"
    }

    public static func noticeAnnouncement(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Remembers the last state and step statuses sent to the notch, so each real
/// change is announced once and repeats are silent. Pure, so the checks cover
/// the dedupe without a session.
public struct NotchAnnouncementTracker: Equatable, Sendable {
    public private(set) var state: SessionState = .idle
    public private(set) var stepStatuses: [String: StepStatus] = [:]

    public init() {}

    public mutating func stateChanged(to next: SessionState) -> String? {
        let line = NotchAccessibility.stateAnnouncement(from: state, to: next)
        state = next
        if next == .idle {
            stepStatuses = [:]
        }
        return line
    }

    /// A new turn drops the previous turn's step statuses, so the same step
    /// ID running again in the next turn is announced.
    public mutating func resetSteps() {
        stepStatuses = [:]
    }

    public mutating func stepChanged(id: String, label: String, status: StepStatus) -> String? {
        defer { stepStatuses[id] = status }
        guard stepStatuses[id] != status else { return nil }
        return NotchAccessibility.stepAnnouncement(label: label, status: status)
    }
}
