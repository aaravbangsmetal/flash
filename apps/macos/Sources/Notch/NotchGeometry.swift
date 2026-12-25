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

    /// The size the shape's radii are measured from: the closed hardware
    /// notch, or the resting pill.
    public var baseSize: CGSize {
        cutout?.size ?? CGSize(width: Tokens.Notch.pillWidth, height: Tokens.Notch.pillHeight)
    }

    /// The compact size while listening or working: the hardware notch plus
    /// `notch.sideWidth` on each side, at the notch's own height. The pill
    /// keeps its resting size.
    public var compactSize: CGSize {
        if let cutout {
            return CGSize(width: cutout.width + Tokens.Notch.sideWidth * 2, height: cutout.height)
        }
        return CGSize(width: Tokens.Notch.pillWidth, height: Tokens.Notch.pillHeight)
    }

    /// The closed shape: exactly the hardware notch, so the black fill is
    /// invisible against it. Nil where there is no notch; the pill hides.
    public var closedSize: CGSize? {
        cutout?.size
    }

    /// The shoulder the compact shape draws on each side.
    public var compactShoulder: CGFloat {
        shoulder(for: compactSize)
    }

    /// The shoulder at full card width; content keeps clear of it.
    public var cardShoulder: CGFloat {
        shoulder(for: CGSize(width: cardWidth, height: cardMaxHeight))
    }

    /// Width beside the hardware notch for the state indicator and the level
    /// bars, inside the compact shoulders.
    public var slotWidth: CGFloat {
        max(0, Tokens.Notch.sideWidth - compactShoulder)
    }

    private func shoulder(for size: CGSize) -> CGFloat {
        NotchShapeGeometry(
            style: hasNotch ? .notched : .pill,
            rect: CGRect(origin: .zero, size: size),
            base: baseSize
        ).shoulder
    }

    public var cardWidth: CGFloat {
        let horizontalMargin = Tokens.Spacing.l * 2
        return min(Tokens.Notch.cardWidth, max(0, screenSize.width - horizontalMargin))
    }

    /// Ceiling for the whole expanded shape, band included.
    public var cardMaxHeight: CGFloat {
        let available = screenSize.height - panelTopOffset - Tokens.Spacing.l - Tokens.Notch.hoverGrow
        return max(0, min(Tokens.Notch.cardMaxHeight, available))
    }

    /// The row at the top of every open shape: the hardware notch's height,
    /// or the resting pill's. The state indicator and level bars live here.
    public var bandHeight: CGFloat {
        cutout?.height ?? Tokens.Notch.pillHeight
    }

    public var cardHorizontalPadding: CGFloat {
        Tokens.Spacing.l + cardShoulder
    }

    public var cardTopPadding: CGFloat {
        Tokens.Spacing.xs
    }

    public var cardBottomPadding: CGFloat {
        Tokens.Spacing.l
    }

    /// Fixed chrome around the card content: the band and top/bottom padding.
    public var cardChromeHeight: CGFloat {
        bandHeight + cardTopPadding + cardBottomPadding
    }

    /// Ceiling for the card's own content, after chrome is removed.
    public var maxContentHeight: CGFloat {
        max(0, cardMaxHeight - cardChromeHeight)
    }

    /// The panel holds the largest card plus the hover growth on each side
    /// and below, so a hovered card is never clipped.
    public var panelSize: CGSize {
        CGSize(
            width: max(cardWidth, compactSize.width) + Tokens.Notch.hoverGrow * 2,
            height: cardMaxHeight + Tokens.Notch.hoverGrow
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

    /// The window frame that fits `rootRect` (shape frame in root
    /// coordinates) plus its hover growth, while the panel is clickable. The
    /// window top stays put.
    public func tightPanelFrame(for rootRect: CGRect) -> CGRect {
        let base = panelFrame
        let grow = Tokens.Notch.hoverGrow
        let grown = CGRect(
            x: rootRect.minX - grow,
            y: rootRect.minY,
            width: rootRect.width + grow * 2,
            height: rootRect.height + grow
        ).intersection(CGRect(origin: .zero, size: panelSize))
        return CGRect(
            x: base.minX + grown.minX,
            y: base.maxY - grown.maxY,
            width: grown.width,
            height: grown.height
        )
    }

    /// The shape's size for a mode. `contentHeight` is the card's own
    /// content; chrome and the card ceiling are applied here. Nil when the
    /// shape is hidden: closed where there is no notch.
    public func surfaceSize(for mode: NotchSurfaceMode, contentHeight: CGFloat) -> CGSize? {
        switch mode {
        case .closed:
            return closedSize
        case .compact:
            return compactSize
        case .expanded:
            let content = min(max(0, contentHeight), maxContentHeight)
            return CGSize(width: cardWidth, height: min(cardMaxHeight, content + cardChromeHeight))
        }
    }

    /// Shape frame in panel coordinates, origin at the top left, centred
    /// under the notch.
    public func shapeFrame(for mode: NotchSurfaceMode, contentHeight: CGFloat) -> CGRect? {
        guard let size = surfaceSize(for: mode, contentHeight: contentHeight) else { return nil }
        return CGRect(x: (panelSize.width - size.width) / 2, y: 0, width: size.width, height: size.height)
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
