import AppKit
import CoreGraphics
import Design
import Foundation

/// The two surfaces Flash grows from: the hardware notch, or a floating pill.
public enum NotchSurface: Equatable, Sendable {
    case notch
    case pill
}

/// Geometry a display reports, in AppKit screen coordinates, plus the derived
/// frames the panel and shape use. Pure so the notch, no-notch and external
/// display cases are tested without a live window.
public struct NotchDisplayMetrics: Equatable, Sendable {
    public let screenFrame: CGRect
    public let visibleFrame: CGRect
    public let auxiliaryTopLeft: CGRect
    public let auxiliaryTopRight: CGRect
    public let safeAreaTop: CGFloat

    public init(
        frame: CGRect,
        visibleFrame: CGRect,
        auxiliaryTopLeft: CGRect,
        auxiliaryTopRight: CGRect,
        safeAreaTop: CGFloat
    ) {
        self.screenFrame = frame
        self.visibleFrame = visibleFrame
        self.auxiliaryTopLeft = auxiliaryTopLeft
        self.auxiliaryTopRight = auxiliaryTopRight
        self.safeAreaTop = safeAreaTop
    }

    public var screenSize: CGSize {
        screenFrame.size
    }

    /// The hardware notch in screen-local coordinates, origin at the top left.
    /// Nil on displays without one, and on external displays.
    public var cutout: CGRect? {
        guard auxiliaryTopLeft.width > 0, auxiliaryTopRight.width > 0 else { return nil }
        let leftEdge = auxiliaryTopLeft.maxX
        let rightEdge = auxiliaryTopRight.minX
        let width = rightEdge - leftEdge
        guard width > 0 else { return nil }
        let height = max(safeAreaTop, auxiliaryTopLeft.height, auxiliaryTopRight.height)
        guard height > 0 else { return nil }
        return CGRect(x: leftEdge - screenFrame.minX, y: 0, width: width, height: height)
    }

    public var hasNotch: Bool {
        cutout != nil
    }

    public var surface: NotchSurface {
        hasNotch ? .notch : .pill
    }

    /// Height of the menu bar: the gap the system leaves at the top of the visible frame.
    public var menuBarHeight: CGFloat {
        max(0, screenFrame.maxY - visibleFrame.maxY)
    }

    /// How far below the screen's top edge the panel starts. The notch shape
    /// joins the screen edge; the pill floats below the menu bar.
    public var panelTopOffset: CGFloat {
        if hasNotch { return 0 }
        return max(menuBarHeight, safeAreaTop) + Tokens.Spacing.s
    }

    /// Horizontal centre of the shape in screen-local coordinates.
    public var centerX: CGFloat {
        cutout?.midX ?? screenSize.width / 2
    }

    /// Listening and thinking size: the notch plus one ear each side, or the
    /// pill. The concave fillets sit outside the ears, so the body itself is
    /// exactly `earWidth` wider than the hardware on each side.
    public var restSize: CGSize {
        if let cutout {
            return CGSize(
                width: cutout.width + (Tokens.Notch.earWidth + Tokens.Notch.earRadius) * 2,
                height: cutout.height
            )
        }
        return CGSize(width: Tokens.Notch.pillWidth, height: Tokens.Notch.pillHeight)
    }

    /// The closed shape: exactly the hardware notch, so the black fill is
    /// invisible against it. Nil where there is no notch; the pill hides.
    public var closedSize: CGSize? {
        cutout?.size
    }

    /// Fillet and bottom-corner radii for each presentation. The closed notch
    /// has no fillet so it never spills past the hardware; the pill is a
    /// capsule at rest and a rounded card when open.
    public func surfaceRadii(for presentation: NotchPresentation) -> NotchSurfaceRadii {
        switch (surface, presentation) {
        case (.notch, .idle):
            return NotchSurfaceRadii(ear: 0, corner: Tokens.Notch.closedCornerRadius)
        case (.notch, .listening), (.notch, .thinking):
            return NotchSurfaceRadii(ear: Tokens.Notch.earRadius, corner: Tokens.Notch.restCornerRadius)
        case (.notch, _):
            return NotchSurfaceRadii(ear: Tokens.Notch.earRadius, corner: Tokens.Notch.cornerRadius)
        case (.pill, .idle), (.pill, .listening), (.pill, .thinking):
            return NotchSurfaceRadii(ear: 0, corner: restSize.height / 2)
        case (.pill, _):
            return NotchSurfaceRadii(ear: 0, corner: Tokens.Notch.cornerRadius)
        }
    }

    /// Horizontal inset that keeps content inside the shape's body, clear of
    /// the concave fillets.
    public var contentInset: CGFloat {
        hasNotch ? Tokens.Notch.earRadius : 0
    }

    public var cardWidth: CGFloat {
        let horizontalMargin = Tokens.Spacing.l * 2
        return min(Tokens.Notch.cardWidth, max(0, screenSize.width - horizontalMargin))
    }

    /// Ceiling for the whole expanded shape, notch band included.
    public var cardMaxHeight: CGFloat {
        let available = screenSize.height - panelTopOffset - Tokens.Spacing.l
        return max(0, min(Tokens.Notch.cardMaxHeight, available))
    }

    /// Hardware notch band reserved at the top of a notched card.
    public var notchBandHeight: CGFloat {
        cutout?.height ?? 0
    }

    public var cardHorizontalPadding: CGFloat {
        Tokens.Spacing.l + contentInset
    }

    public var cardTopPadding: CGFloat {
        hasNotch ? Tokens.Spacing.s : Tokens.Spacing.m
    }

    public var cardBottomPadding: CGFloat {
        Tokens.Spacing.m
    }

    /// Fixed chrome around the card content: notch band and top/bottom padding.
    public var cardChromeHeight: CGFloat {
        notchBandHeight + cardTopPadding + cardBottomPadding
    }

    /// Ceiling for the card's own content, after chrome is removed.
    public var maxContentHeight: CGFloat {
        max(0, cardMaxHeight - cardChromeHeight)
    }

    public var panelSize: CGSize {
        CGSize(
            width: max(cardWidth, restSize.width),
            height: cardMaxHeight
        )
    }

    /// Panel frame in global AppKit screen coordinates (origin bottom left).
    public var panelFrame: CGRect {
        let size = panelSize
        return CGRect(
            x: screenFrame.minX + centerX - size.width / 2,
            y: screenFrame.maxY - panelTopOffset - size.height,
            width: size.width,
            height: size.height
        )
    }

    /// The window frame that fits exactly `rootRect` (shape frame in root
    /// coordinates) while the panel is clickable. The window top stays put.
    public func tightPanelFrame(for rootRect: CGRect) -> CGRect {
        let base = panelFrame
        return CGRect(
            x: base.minX + rootRect.minX,
            y: base.maxY - rootRect.maxY,
            width: rootRect.width,
            height: rootRect.height
        )
    }

    /// Shape frame in panel coordinates, origin at the top left. `contentHeight`
    /// is the card's own content; chrome and the card ceiling are applied here.
    public func shapeFrame(for presentation: NotchPresentation, contentHeight: CGFloat) -> CGRect? {
        switch presentation {
        case .idle:
            return nil
        case .listening, .thinking:
            let size = restSize
            return CGRect(
                x: (panelSize.width - size.width) / 2,
                y: 0,
                width: size.width,
                height: size.height
            )
        case .acting, .speaking, .confirm:
            let content = min(max(0, contentHeight), maxContentHeight)
            return CGRect(
                x: (panelSize.width - cardWidth) / 2,
                y: 0,
                width: cardWidth,
                height: min(cardMaxHeight, content + cardChromeHeight)
            )
        }
    }
}

@MainActor
public extension NotchDisplayMetrics {
    init(screen: NSScreen) {
        self.init(
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            auxiliaryTopLeft: screen.auxiliaryTopLeftArea ?? .zero,
            auxiliaryTopRight: screen.auxiliaryTopRightArea ?? .zero,
            safeAreaTop: screen.safeAreaInsets.top
        )
    }
}

/// The two radii `NotchShape` animates between states.
public struct NotchSurfaceRadii: Equatable, Sendable {
    public let ear: CGFloat
    public let corner: CGFloat

    public init(ear: CGFloat, corner: CGFloat) {
        self.ear = ear
        self.corner = corner
    }
}

/// Picks the display the notch lives on: the one with a notch, else the main display.
public enum NotchScreenSelection {
    public static func select(hasNotch: [Bool], mainIndex: Int?) -> Int? {
        if let mainIndex, hasNotch.indices.contains(mainIndex), hasNotch[mainIndex] {
            return mainIndex
        }
        if let notchIndex = hasNotch.firstIndex(of: true) {
            return notchIndex
        }
        if let mainIndex, hasNotch.indices.contains(mainIndex) {
            return mainIndex
        }
        return hasNotch.isEmpty ? nil : 0
    }

    @MainActor
    public static func metrics(
        for screens: [NSScreen],
        main: NSScreen?
    ) -> (metrics: NotchDisplayMetrics, screen: NSScreen)? {
        let entries = screens.map { (screen: $0, metrics: NotchDisplayMetrics(screen: $0)) }
        let mainIndex = main.flatMap { mainScreen in
            entries.firstIndex { $0.screen === mainScreen }
        }
        guard let index = select(hasNotch: entries.map(\.metrics.hasNotch), mainIndex: mainIndex) else {
            return nil
        }
        return (entries[index].metrics, entries[index].screen)
    }
}
