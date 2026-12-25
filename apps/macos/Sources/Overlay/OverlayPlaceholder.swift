import CoreGraphics
import Foundation
import Shared

/// Stands in until P1.2 replaces it with the real overlay windows.
@MainActor
public final class PlaceholderOverlayPresenter: OverlayPresenting {
    public init() {}

    public func point(at target: ScreenTarget, label: String?) {}
    public func ripple(at point: CGPoint) {}
    public func mark(_ mark: DrawMark) {}
    public func edit(id: String, style: DrawStyle?, at: ScreenTarget?) {}
    public func erase(id: String?) {}
    public func showText(_ text: String, near target: ScreenTarget?, size: TextSize, pinned: Bool) {}
}
