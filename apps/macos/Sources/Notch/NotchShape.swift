import Design
import SwiftUI

/// The notch and pill silhouette.
///
/// Notched: the top edge spans the whole rect and joins the screen edge. Each
/// top corner is a concave shoulder that leaves the top edge tangentially and
/// turns straight down into the body, so the shape flows out of the menu bar
/// instead of meeting it at a sharp corner. The body below has
/// continuous-curvature bottom corners. Pill: a continuous rounded rectangle
/// with every corner rounded.
///
/// Every radius is derived from the rect, relative to `base` (the closed
/// hardware notch, or the resting pill). As the shape springs between sizes,
/// its shoulders and corners scale with it in the same frame, so size and
/// radius always move together and never need their own animation.
public struct NotchShape: Shape {
    public enum Style: Equatable, Sendable {
        case notched
        case pill
    }

    public let style: Style
    public let base: CGSize

    public init(style: Style, base: CGSize) {
        self.style = style
        self.base = base
    }

    public func path(in rect: CGRect) -> Path {
        let geometry = NotchShapeGeometry(style: style, rect: rect, base: base)
        let body = UnevenRoundedRectangle(
            topLeadingRadius: geometry.topRadius,
            bottomLeadingRadius: geometry.bottomRadius,
            bottomTrailingRadius: geometry.bottomRadius,
            topTrailingRadius: geometry.topRadius,
            style: .continuous
        ).path(in: geometry.body)
        let ear = geometry.shoulder
        guard ear > 0 else { return body }

        // Each shoulder is a closed patch: along the top edge, down a cubic
        // that is horizontal where it leaves the menu bar edge and vertical
        // where it meets the body's side, then back through the body's square
        // top corner. The patch overlaps the body there, so the union has no seam.
        let top = rect.minY
        let left = rect.minX
        let right = rect.maxX
        let handle = ear * Self.shoulderHandle
        var shoulders = Path()
        shoulders.move(to: CGPoint(x: left, y: top))
        shoulders.addCurve(
            to: CGPoint(x: left + ear, y: top + ear),
            control1: CGPoint(x: left + handle, y: top),
            control2: CGPoint(x: left + ear, y: top + ear - handle)
        )
        shoulders.addLine(to: CGPoint(x: left + ear * 2, y: top + ear))
        shoulders.addLine(to: CGPoint(x: left + ear * 2, y: top))
        shoulders.closeSubpath()

        shoulders.move(to: CGPoint(x: right, y: top))
        shoulders.addLine(to: CGPoint(x: right - ear * 2, y: top))
        shoulders.addLine(to: CGPoint(x: right - ear * 2, y: top + ear))
        shoulders.addLine(to: CGPoint(x: right - ear, y: top + ear))
        shoulders.addCurve(
            to: CGPoint(x: right, y: top),
            control1: CGPoint(x: right - ear, y: top + ear - handle),
            control2: CGPoint(x: right - handle, y: top)
        )
        shoulders.closeSubpath()
        return body.union(shoulders)
    }

    /// Cubic handle length as a fraction of the shoulder: close to a circular
    /// quarter, slightly fuller so the curve's ends blend into the straight edges.
    static let shoulderHandle: CGFloat = 0.6
}

/// The radii and body rect behind `NotchShape`, derived from the rect and the
/// shape's base size. Pure so the checks can assert the silhouette, and how
/// it scales, without rasterising it.
public struct NotchShapeGeometry: Equatable, Sendable {
    /// The concave shoulder actually drawn on each side.
    public let shoulder: CGFloat
    /// The rect below the shoulders; equal to the full rect for the pill.
    public let body: CGRect
    public let topRadius: CGFloat
    public let bottomRadius: CGFloat

    public init(style: NotchShape.Style, rect: CGRect, base: CGSize) {
        let drop = max(0, rect.height - base.height)
        switch style {
        case .notched:
            // The shoulder grows as the shape widens past the hardware, and
            // the corners as it drops below it. Both start from the closed
            // shape's own values, so the closed shape is exactly the notch.
            let spread = max(0, (rect.width - base.width) / 2)
            let shoulder = max(0, min(
                spread * Tokens.Notch.shoulderGrowth,
                Tokens.Notch.shoulderRadiusMax,
                rect.height / 2,
                rect.width / 4
            ))
            let body = CGRect(
                x: rect.minX + shoulder,
                y: rect.minY,
                width: max(0, rect.width - shoulder * 2),
                height: rect.height
            )
            let corner = min(
                Tokens.Notch.closedCornerRadius + drop * Tokens.Notch.cornerGrowth,
                Tokens.Notch.cornerRadiusMax
            )
            self.shoulder = shoulder
            self.body = body
            self.topRadius = 0
            self.bottomRadius = max(0, min(corner, rect.height - shoulder, body.width / 2))
        case .pill:
            // A capsule at rest; the corners then grow toward the card radius
            // without ever passing half the height.
            let resting = base.height / 2
            let corner = max(resting, min(resting + drop * Tokens.Notch.cornerGrowth, Tokens.Notch.cornerRadiusMax))
            let radius = max(0, min(corner, rect.height / 2, rect.width / 2))
            self.shoulder = 0
            self.body = rect
            self.topRadius = radius
            self.bottomRadius = radius
        }
    }
}
