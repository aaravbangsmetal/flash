import Foundation

/// The four first-launch steps from docs/behaviour.md › First launch.
public enum OnboardingStep: Int, CaseIterable, Sendable, Equatable {
    case welcome
    case permissions
    case brain
    case tryIt

    public var number: Int { rawValue + 1 }
    public static var count: Int { allCases.count }
}

/// Decides when the welcome notch reveal runs: once per onboarding, only on
/// the Welcome step and only while onboarding is unfinished.
public struct OnboardingRevealTrigger: Equatable, Sendable {
    public private(set) var didReveal = false

    public init() {}

    public mutating func shouldReveal(step: OnboardingStep, completed: Bool) -> Bool {
        guard step == .welcome, !completed, !didReveal else { return false }
        didReveal = true
        return true
    }
}

/// Pure step transitions, so the flow is tested without a window.
public struct OnboardingFlow: Equatable, Sendable {
    public private(set) var step: OnboardingStep

    public init(step: OnboardingStep = .welcome) {
        self.step = step
    }

    public var isFirst: Bool { step == OnboardingStep.allCases.first }
    public var isLast: Bool { step == OnboardingStep.allCases.last }

    public var progress: Double {
        Double(step.number) / Double(OnboardingStep.count)
    }

    /// Moves to the next step. Returns true when the last step was already
    /// showing, so the caller should finish instead.
    @discardableResult
    public mutating func advance() -> Bool {
        guard let next = OnboardingStep(rawValue: step.rawValue + 1) else {
            return true
        }
        step = next
        return false
    }

    @discardableResult
    public mutating func back() -> Bool {
        guard let previous = OnboardingStep(rawValue: step.rawValue - 1) else {
            return false
        }
        step = previous
        return true
    }
}
