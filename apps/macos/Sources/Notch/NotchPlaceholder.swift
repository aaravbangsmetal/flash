import Foundation
import Shared

/// Stands in until P1.1 replaces it with the real notch panel.
@MainActor
public final class PlaceholderNotchPresenter: NotchPresenting {
    public var state: SessionState = .idle
    public var steps: [NotchStep] = []
    public var answer: String = ""

    public init() {}

    public func confirm(id: String, text: String, target: ScreenTarget?) async -> Bool {
        false
    }
}
