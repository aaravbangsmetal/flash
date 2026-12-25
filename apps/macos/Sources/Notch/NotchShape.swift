import Design
import SwiftUI

/// The notch and pill silhouette.
///
/// Notched: the top edge spans the whole rect and joins the screen edge. Each
/// top corner is a concave fillet of `earRadius` that leaves the top edge
/// tangentially and turns straight down into the body, so the shape flows out
/// of the menu bar instead of meeting it at a sharp corner. The body below is
/// inset by `earRadius` on each side and has continuous-curvature bottom
/// corners. Pill: a continuous rounded rectangle with every corner rounded.
///
/// Both radii are animatable, so a single shape springs between the closed,
/// resting and card sizes without swapping views.
public struct NotchShape: Shape {
    public enum Style: Equatable, Sendable {
        case notched
        case pill
    }

    public let style: Style
    public var earRadius: CGFloat
    public var cornerRadius: CGFloat

    public init(
        style: Style,
        earRadius: CGFloat = Tokens.Notch.earRadius,
        cornerRadius: CGFloat = Tokens.Notch.cornerRadius
    ) {
        self.style = style
        self.earRadius = earRadius
        self.cornerRadius = cornerRadius
    }

    public var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(earRadius, cornerRadius) }
        set {
            earRadius = newValue.first
            cornerRadius = newValue.second
        }
    }

    public func path(in rect: CGRect) -> Path {
        let geometry = NotchShapeGeometry(
            style: style,
            rect: rect,
            earRadius: earRadius,
            cornerRadius: cornerRadius
        )
        let body = UnevenRoundedRectangle(
            topLeadingRadius: geometry.topRadius,
            bottomLeadingRadius: geometry.bottomRadius,
            bottomTrailingRadius: geometry.bottomRadius,
            topTrailingRadius: geometry.topRadius,
            style: .continuous
        ).path(in: geometry.body)
        let ear = geometry.ear
        guard ear > 0 else { return body }

        // Each ear is a closed patch: along the top edge, down the fillet to
        // the body's side, then back through the body's square top corner.
        // The patch overlaps the body there, so the union has no seam.
        var ears = Path()
        let top = rect.minY
        let left = rect.minX
        let right = rect.maxX
        ears.move(to: CGPoint(x: left, y: top))
        ears.addQuadCurve(
            to: CGPoint(x: left + ear, y: top + ear),
            control: CGPoint(x: left + ear, y: top)
        )
        ears.addLine(to: CGPoint(x: left + ear * 2, y: top + ear))
        ears.addLine(to: CGPoint(x: left + ear * 2, y: top))
        ears.closeSubpath()

        ears.move(to: CGPoint(x: right, y: top))
        ears.addLine(to: CGPoint(x: right - ear * 2, y: top))
        ears.addLine(to: CGPoint(x: right - ear * 2, y: top + ear))
        ears.addLine(to: CGPoint(x: right - ear, y: top + ear))
        ears.addQuadCurve(
            to: CGPoint(x: right, y: top),
            control: CGPoint(x: right - ear, y: top)
        )
        ears.closeSubpath()
        return body.union(ears)
    }
}

/// The clamped radii and body rect behind `NotchShape`, kept pure so the
/// checks can assert the silhouette without rasterising it.
public struct NotchShapeGeometry: Equatable, Sendable {
    /// The concave fillet actually drawn, after clamping to the rect.
    public let ear: CGFloat
    /// The rect below the ears; equal to the full rect for the pill.
    public let body: CGRect
    public let topRadius: CGFloat
    public let bottomRadius: CGFloat

    public init(style: NotchShape.Style, rect: CGRect, earRadius: CGFloat, cornerRadius: CGFloat) {
        switch style {
        case .notched:
            // Ears and the bottom corners share the height; neither may cross
            // the other, and the body keeps a positive width.
            let ear = max(0, min(earRadius, rect.height / 2, rect.width / 4))
            let body = CGRect(
                x: rect.minX + ear,
                y: rect.minY,
                width: max(0, rect.width - ear * 2),
                height: rect.height
            )
            self.ear = ear
            self.body = body
            self.topRadius = 0
            self.bottomRadius = max(0, min(cornerRadius, rect.height - ear, body.width / 2))
        case .pill:
            let radius = max(0, min(cornerRadius, rect.height / 2, rect.width / 2))
            self.ear = 0
            self.body = rect
            self.topRadius = radius
            self.bottomRadius = radius
        }
    }
}
