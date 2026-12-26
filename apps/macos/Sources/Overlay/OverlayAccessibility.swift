import Design
import Foundation
import Shared

/// VoiceOver text for what the overlay draws: marks, on-screen text cards and
/// the cursor label. Pure, so the checks verify it without a display.
public enum OverlayAccessibility {
    public static func markLabel(_ mark: OverlayMark) -> String {
        switch mark.kind {
        case .arrow: return "Flash drew an arrow"
        case .circle: return "Flash drew a circle"
        case .box: return "Flash drew a box"
        case .highlight: return "Flash highlighted an area"
        case .text:
            let text = (mark.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "Flash wrote a note" : "Flash wrote: \(text)"
        }
    }

    public static func markLabels(_ marks: [OverlayMark]) -> [String] {
        marks.map(markLabel)
    }

    public static func textCardLabel(_ text: String) -> String {
        "Flash says: \(text)"
    }

    public static func cursorLabel(_ text: String) -> String {
        "Flash cursor: \(text)"
    }
}
