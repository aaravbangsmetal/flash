import Accessibility
import Foundation

/// Posts one VoiceOver announcement. The system ignores it when VoiceOver is
/// off, so callers never need to check. Empty and whitespace text is skipped.
@MainActor
public enum VoiceOverAnnouncer {
    public static func post(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        AccessibilityNotification.Announcement(trimmed).post()
    }
}
