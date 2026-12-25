import CoreGraphics
import Design
import Foundation
import Shared
import SwiftUI

/// Placement for the parts of the overlay that are SwiftUI views rather than
/// canvas paths. Each takes the view's measured size and keeps the whole frame
/// inside the screen's visible area, clear of the menu bar, notch and Dock.
public enum OverlayLayout {
    /// The area labels and cards must stay inside, in screen-local points.
    public static func safeArea(on screen: OverlayScreen, inset: CGFloat) -> CGRect {
        let area = screen.localVisibleFrame.insetBy(dx: inset, dy: inset)
        return area.isNull ? screen.localVisibleFrame : area
    }

    /// The label capsule beside a cursor whose tip is at a global point. It
    /// sits to the right of the pointer, centred on its body, and flips to the
    /// left when it would run off the right edge.
    public static func labelFrame(
        cursor: CGPoint,
        cursorSide: CGFloat,
        labelSize: CGSize,
        on screen: OverlayScreen
    ) -> CGRect {
        let tip = OverlayGeometry.localPoint(cursor, on: screen)
        let area = safeArea(on: screen, inset: Tokens.Spacing.s)
        let gap = Tokens.Cursor.labelGap
        var x = tip.x + cursorSide + gap
        if x + labelSize.width > area.maxX {
            x = tip.x - gap - labelSize.width
        }
        let y = tip.y + cursorSide / 2 - labelSize.height / 2
        return clamp(
            CGRect(origin: CGPoint(x: x, y: y), size: labelSize),
            into: area
        )
    }

    /// An on-screen text card near an anchor point: below and to the right,
    /// flipping left or above when there is no room, then clamped on screen.
    public static func textFrame(
        anchor: CGPoint,
        cardSize: CGSize,
        on screen: OverlayScreen
    ) -> CGRect {
        let local = OverlayGeometry.localPoint(anchor, on: screen)
        let area = safeArea(on: screen, inset: Tokens.Spacing.m)
        let gap = Tokens.Spacing.m
        var x = local.x + gap
        if x + cardSize.width > area.maxX {
            x = local.x - gap - cardSize.width
        }
        var y = local.y + gap
        if y + cardSize.height > area.maxY {
            y = local.y - gap - cardSize.height
        }
        return clamp(CGRect(origin: CGPoint(x: x, y: y), size: cardSize), into: area)
    }

    /// Moves `frame` inside `area`. A frame larger than the area keeps its
    /// top-left corner in view, since that is where reading starts.
    public static func clamp(_ frame: CGRect, into area: CGRect) -> CGRect {
        let x = min(max(frame.minX, area.minX), max(area.minX, area.maxX - frame.width))
        let y = min(max(frame.minY, area.minY), max(area.minY, area.maxY - frame.height))
        return CGRect(x: x, y: y, width: frame.width, height: frame.height)
    }
}

/// Measures its one child and places it where `place` says, in the stage's
/// full-screen coordinate space. A layout pass, so the measured size is used
/// in the same frame it is drawn.
struct MeasuredPlacement: Layout {
    enum Kind {
        case label(cursor: CGPoint, cursorSide: CGFloat)
        case text(anchor: CGPoint)
    }

    let kind: Kind
    let screen: OverlayScreen

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        // Labels and cards never grow wider than an on-screen text card; a
        // long label truncates instead of running off the screen.
        let size = child.sizeThatFits(ProposedViewSize(width: Tokens.Marks.textWidth, height: nil))
        let frame: CGRect
        switch kind {
        case .label(let cursor, let side):
            frame = OverlayLayout.labelFrame(cursor: cursor, cursorSide: side, labelSize: size, on: screen)
        case .text(let anchor):
            frame = OverlayLayout.textFrame(anchor: anchor, cardSize: size, on: screen)
        }
        child.place(
            at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(size)
        )
    }
}
