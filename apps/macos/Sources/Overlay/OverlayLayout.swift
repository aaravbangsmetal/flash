import CoreGraphics
import Design
import Foundation
import Shared

/// Placement for the parts of the overlay that are SwiftUI views rather than
/// canvas paths.
public enum OverlayLayout {
    /// Where the label capsule's top-left corner sits for a cursor at a global
    /// point, in the screen's local top-left points.
    public static func labelOrigin(
        cursor: CGPoint,
        on screen: OverlayScreen,
        cursorSize: CursorSize
    ) -> CGPoint {
        let local = OverlayGeometry.localPoint(cursor, on: screen)
        let side = Tokens.Cursor.size * CursorMotion.cursorScale(for: cursorSize)
        return CGPoint(
            x: local.x + side + Tokens.Cursor.labelGap,
            y: local.y
        )
    }

    /// Where an on-screen text card's top-left corner sits near an anchor
    /// point, kept inside the screen when the anchor is near an edge.
    public static func textOrigin(
        anchor: CGPoint,
        on screen: OverlayScreen
    ) -> CGPoint {
        let local = OverlayGeometry.localPoint(anchor, on: screen)
        let inset = Tokens.Spacing.m
        let maxX = max(inset, screen.frame.width - Tokens.Marks.textWidth - Tokens.Spacing.l)
        let desiredX = local.x + Tokens.Spacing.m
        let x = min(max(inset, desiredX), maxX)
        let desiredY = local.y + Tokens.Spacing.m
        let y = min(max(inset, desiredY), max(inset, screen.frame.height - Tokens.Spacing.l))
        return CGPoint(x: x, y: y)
    }
}
