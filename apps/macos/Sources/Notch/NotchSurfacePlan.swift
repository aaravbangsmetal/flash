import Design
import Shared

/// How far the shape is open. Ordered, so a move to a lower mode closes with
/// the crisp spring and a move to a higher one opens with the lively spring.
public enum NotchSurfaceMode: Int, Comparable, Sendable {
    /// Exactly the hardware notch (or nothing, for the pill).
    case closed
    /// Widened sideways beside the notch, at the notch's height: a live status.
    case compact
    /// Dropped below the notch into a card sized to its content.
    case expanded

    public static func < (lhs: NotchSurfaceMode, rhs: NotchSurfaceMode) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// The small state indicator on the left shoulder. Each is a plain SF Symbol
/// that names what Flash is doing, not a mark.
public enum NotchIndicator: String, Equatable, Sendable, CaseIterable {
    case listening
    case thinking
    case acting
    case speaking

    public var symbol: String {
        switch self {
        case .listening:
            return "mic.fill"
        case .thinking:
            return "ellipsis"
        case .acting:
            return "cursorarrow"
        case .speaking:
            return "speaker.wave.2.fill"
        }
    }

    public var accessibilityLabel: String {
        switch self {
        case .listening:
            return "Flash is listening"
        case .thinking:
            return "Flash is thinking"
        case .acting:
            return "Flash is working"
        case .speaking:
            return "Flash is answering"
        }
    }
}

/// What sits on the right shoulder.
public enum NotchAccessory: Equatable, Sendable {
    case none
    /// Live level bars from the measured voice level: yours while listening,
    /// Flash's own while it speaks.
    case levels
    /// A progress indicator while Flash thinks or works.
    case progress
}

/// The card's main section. Changing it cross-fades inside the open card.
public enum NotchCardSection: String, Equatable, Sendable {
    /// Only the request: your words as you speak, or while Flash thinks.
    case request
    case steps
    case answer
    case confirm
}

/// What the one notch shape shows for a presentation and its content. Pure,
/// so the rule that the shape drops below the notch only when there is text
/// to show is tested without a window.
public struct NotchSurfacePlan: Equatable, Sendable {
    public let mode: NotchSurfaceMode
    public let indicator: NotchIndicator?
    public let accessory: NotchAccessory
    public let section: NotchCardSection?
    /// True when the open card takes the pointer: Stop, scrolling an answer,
    /// selecting text, Deny and Allow. Listening and thinking stay
    /// click-through so the menu bar beside the notch keeps working.
    public let isInteractive: Bool

    public init(presentation: NotchPresentation, request: String, steps: [NotchStep], answer: String) {
        let hasRequest = !request.isEmpty
        switch presentation {
        case .idle:
            self.init(mode: .closed, indicator: nil, accessory: .none, section: nil)
        case .listening:
            self.init(
                mode: hasRequest ? .expanded : .compact,
                indicator: .listening,
                accessory: .levels,
                section: hasRequest ? .request : nil
            )
        case .thinking:
            self.init(
                mode: hasRequest ? .expanded : .compact,
                indicator: .thinking,
                accessory: .progress,
                section: hasRequest ? .request : nil
            )
        case .acting:
            let open = hasRequest || !steps.isEmpty
            // Once steps show, the running step carries the activity, so the
            // band doesn't repeat it.
            self.init(
                mode: open ? .expanded : .compact,
                indicator: .acting,
                accessory: steps.isEmpty ? .progress : .none,
                section: open ? .steps : nil
            )
        case .speaking:
            let open = hasRequest || !answer.isEmpty
            self.init(
                mode: open ? .expanded : .compact,
                indicator: .speaking,
                accessory: .levels,
                section: open ? .answer : nil
            )
        case .confirm:
            self.init(mode: .expanded, indicator: nil, accessory: .none, section: .confirm)
        }
    }

    private init(
        mode: NotchSurfaceMode,
        indicator: NotchIndicator?,
        accessory: NotchAccessory,
        section: NotchCardSection?
    ) {
        self.mode = mode
        self.indicator = indicator
        self.accessory = accessory
        self.section = section
        switch section {
        case .steps, .answer, .confirm:
            self.isInteractive = mode == .expanded
        case .request, nil:
            self.isInteractive = false
        }
    }
}
