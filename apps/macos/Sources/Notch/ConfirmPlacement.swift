import AppKit
import CoreGraphics
import Design

/// One display for confirm placement, in protocol coordinates: global points,
/// origin at the main display's top-left corner, y down (docs/protocol.md ›
/// Tools).
public struct ConfirmScreen: Equatable, Sendable {
    public let frame: CGRect
    /// The part of the display apps may use: below the menu bar and the
    /// notch, above the Dock.
    public let visibleFrame: CGRect

    public init(frame: CGRect, visibleFrame: CGRect) {
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// Where the confirmation card goes when the core names a target
/// (docs/behaviour.md › Asking first): next to Flash's cursor at the target,
/// fully on screen. Pure, so every edge case is checked without a window.
public enum ConfirmPlacement {
    /// The card's frame in protocol coordinates, or nil when the target is on
    /// no display or the display is too small, in which case the notch card
    /// asks instead.
    public static func frame(
        target: CGPoint,
        cardSize: CGSize,
        screens: [ConfirmScreen]
    ) -> CGRect? {
        guard target.x.isFinite, target.y.isFinite,
              cardSize.width > 0, cardSize.height > 0,
              let screen = screens.first(where: { contains($0.frame, target) }) else {
            return nil
        }
        let inset = Tokens.Confirm.screenInset
        let area = screen.visibleFrame.intersection(screen.frame).insetBy(dx: inset, dy: inset)
        guard !area.isNull, area.width >= cardSize.width, area.height >= cardSize.height else {
            return nil
        }
        let gap = Tokens.Confirm.targetGap
        // Below the cursor and its label first, so the card never covers what
        // it asks about; above when the bottom of the screen is too close.
        var y = target.y + gap
        if y + cardSize.height > area.maxY {
            y = target.y - gap - cardSize.height
        }
        y = clamp(y, lower: area.minY, upper: area.maxY - cardSize.height)
        // The card's leading text lines up just inside the cursor's tip.
        let x = clamp(
            target.x - Tokens.Spacing.l,
            lower: area.minX,
            upper: area.maxX - cardSize.width
        )
        return CGRect(x: x, y: y, width: cardSize.width, height: cardSize.height)
    }

    /// Converts a protocol frame to an AppKit window frame (origin bottom
    /// left, y up) given the primary display's height.
    public static func appKitFrame(topLeft frame: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: frame.minX,
            y: primaryHeight - frame.maxY,
            width: frame.width,
            height: frame.height
        )
    }

    /// Converts an AppKit screen rect to protocol coordinates.
    public static func topLeftFrame(appKit frame: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: frame.minX,
            y: primaryHeight - frame.maxY,
            width: frame.width,
            height: frame.height
        )
    }

    /// The primary display's top edge: the display at the AppKit origin.
    public static func primaryHeight(appKitFrames: [CGRect]) -> CGFloat {
        if let primary = appKitFrames.first(where: { $0.origin == .zero }) {
            return primary.maxY
        }
        return appKitFrames.map(\.maxY).max() ?? 0
    }

    @MainActor
    static func currentScreens() -> (screens: [ConfirmScreen], primaryHeight: CGFloat) {
        let primaryHeight = primaryHeight(appKitFrames: NSScreen.screens.map(\.frame))
        let screens = NSScreen.screens.map { screen in
            ConfirmScreen(
                frame: topLeftFrame(appKit: screen.frame, primaryHeight: primaryHeight),
                visibleFrame: topLeftFrame(appKit: screen.visibleFrame, primaryHeight: primaryHeight)
            )
        }
        return (screens, primaryHeight)
    }

    private static func contains(_ frame: CGRect, _ point: CGPoint) -> Bool {
        point.x >= frame.minX && point.x < frame.maxX
            && point.y >= frame.minY && point.y < frame.maxY
    }

    private static func clamp(_ value: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
        min(max(value, lower), max(lower, upper))
    }
}
