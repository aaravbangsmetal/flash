import CoreGraphics
import Foundation
import Observation
import Shared

/// A question waiting for Deny or Allow.
public struct NotchConfirm: Equatable, Sendable, Identifiable {
    public let id: String
    public let text: String
    public let target: ScreenTarget?

    public init(id: String, text: String, target: ScreenTarget? = nil) {
        self.id = id
        self.text = text
        self.target = target
    }
}

/// Every visual the notch can show. `confirm` overlays the current state.
public enum NotchPresentation: Equatable, Sendable {
    case idle
    case listening
    case thinking
    case acting
    case speaking
    case confirm(NotchConfirm)
}

/// The notch's state machine. Pure apart from the confirm continuation, so the
/// step card, answers and confirmations are tested without a window.
@MainActor
@Observable
public final class NotchModel {
    public var state: SessionState = .idle {
        didSet { stateChanged(from: oldValue) }
    }

    public var steps: [NotchStep] = []
    public var answer: String = ""
    /// The user's turn, shown at the top of the card. Empty hides the line.
    public var request: String = ""
    /// The route the coordinator reports. The card no longer shows it: the
    /// brain is a setting, not part of the task (docs/design.md › The notch).
    public var route: String = ""
    /// 0...1 measured voice level; nil means no audio. Every publish, even
    /// of an equal value, pushes one sample into `levelHistory`.
    public var voiceLevel: Double? {
        didSet { levelHistory.push(voiceLevel) }
    }
    /// The level bars' rolling history, newest first.
    public private(set) var levelHistory = LevelHistory()
    public private(set) var pendingConfirm: NotchConfirm?
    /// True while the pending question is shown at its target instead of in
    /// the notch card, which then keeps showing the current state.
    public private(set) var confirmAtTarget = false
    /// Called when the Stop button is pressed. Wired by the coordinator in P1.7.
    @ObservationIgnored public var onStop: (() -> Void)?

    @ObservationIgnored private var confirmContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored var onPresentationChange: (() -> Void)?
    @ObservationIgnored var onSurfaceFrameChange: ((CGRect?) -> Void)?
    @ObservationIgnored var surfaceFrame: CGRect? {
        didSet {
            if surfaceFrame != oldValue {
                onSurfaceFrameChange?(surfaceFrame)
            }
        }
    }

    public init() {}

    public var presentation: NotchPresentation {
        if let pendingConfirm, !confirmAtTarget {
            return .confirm(pendingConfirm)
        }
        switch state {
        case .idle:
            return .idle
        case .listening:
            return .listening
        case .thinking:
            return .thinking
        case .acting:
            return .acting
        case .speaking:
            return .speaking
        }
    }

    /// Shows the question and suspends until the user answers. A second
    /// question while one is pending denies the first, so a continuation never leaks.
    /// `atTarget` keeps the notch on its current state while a card at the
    /// target asks instead.
    public func requestConfirm(
        id: String,
        text: String,
        target: ScreenTarget?,
        atTarget: Bool = false
    ) async -> Bool {
        if confirmContinuation != nil {
            resolveConfirm(allow: false)
        }
        let request = NotchConfirm(id: id, text: text, target: target)
        return await withCheckedContinuation { continuation in
            confirmContinuation = continuation
            confirmAtTarget = atTarget
            pendingConfirm = request
            onPresentationChange?()
        }
    }

    public func resolveConfirm(allow: Bool) {
        guard let continuation = confirmContinuation else { return }
        confirmContinuation = nil
        pendingConfirm = nil
        confirmAtTarget = false
        onPresentationChange?()
        continuation.resume(returning: allow)
    }

    public func requestStop() {
        onStop?()
    }

    private func stateChanged(from oldValue: SessionState) {
        if state == .idle {
            resolveConfirm(allow: false)
            if oldValue != .idle {
                steps = []
                answer = ""
                request = ""
                route = ""
                voiceLevel = nil
            }
        }
        onPresentationChange?()
    }
}
