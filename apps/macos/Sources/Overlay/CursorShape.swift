import CoreGraphics
import Design
import Foundation
import Shared

/// Flash's own arrow pointer: a sharp tip, a straight left edge, a long
/// diagonal to the wing and an angled tail. The tip is the hotspot and sits
/// exactly at `origin`, so drawing the pointer at a target puts the tip on the
/// target point. Every corner except the tip is softened slightly.
public enum CursorShape {
    /// Vertices in a unit box whose height is the pointer size, clockwise
    /// from the tip (y grows downward).
    static let vertices: [CGPoint] = [
        CGPoint(x: 0, y: 0),          // tip: the hotspot
        CGPoint(x: 0, y: 0.80),       // foot of the straight left edge
        CGPoint(x: 0.215, y: 0.615),  // base meets the tail
        CGPoint(x: 0.355, y: 0.94),   // tail, outer corner
        CGPoint(x: 0.47, y: 0.89),    // tail, end
        CGPoint(x: 0.335, y: 0.575),  // tail meets the wing's base
        CGPoint(x: 0.60, y: 0.575),   // wing
    ]

    /// Softening for every corner but the tip, as a fraction of the size.
    private static let cornerRatio: CGFloat = 0.035

    /// The hotspot for a pointer drawn at `origin`: the tip itself.
    public static func hotspot(origin: CGPoint = .zero) -> CGPoint {
        origin
    }

    /// The pointer outline in local points; `size` is its height.
    public static func path(size: CGFloat, origin: CGPoint = .zero) -> CGPath {
        let side = max(size, 0)
        let path = CGMutablePath()
        guard side > 0 else { return path }
        let points = vertices.map { vertex in
            CGPoint(x: origin.x + vertex.x * side, y: origin.y + vertex.y * side)
        }
        let count = points.count
        let radius = side * cornerRatio

        // The tip stays a true point. Each other corner becomes a short quad
        // curve between two points cut back along its edges.
        path.move(to: points[0])
        for index in 1..<count {
            let previous = points[index - 1]
            let corner = points[index]
            let next = points[(index + 1) % count]
            let cut = min(radius, distance(corner, previous) / 2, distance(corner, next) / 2)
            let toPrevious = unitVector(from: corner, to: previous)
            let toNext = unitVector(from: corner, to: next)
            path.addLine(to: CGPoint(x: corner.x + toPrevious.x * cut, y: corner.y + toPrevious.y * cut))
            path.addQuadCurve(
                to: CGPoint(x: corner.x + toNext.x * cut, y: corner.y + toNext.y * cut),
                control: corner
            )
        }
        path.closeSubpath()
        return path
    }

    /// The box the shape occupies at a given cursor scale.
    public static func bounds(size: CGFloat, origin: CGPoint = .zero) -> CGRect {
        path(size: size, origin: origin).boundingBoxOfPath
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(b.x - a.x, b.y - a.y)
    }

    private static func unitVector(from a: CGPoint, to b: CGPoint) -> CGPoint {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let length = hypot(dx, dy)
        guard length > 0 else { return .zero }
        return CGPoint(x: dx / length, y: dy / length)
    }
}

/// The pointer's size: the system arrow's height where AppKit reports it,
/// scaled by `cursor.systemScale` and the Look › cursor size setting, else the
/// `cursor.size` token.
public enum CursorMetrics {
    public static func side(systemPointerHeight: CGFloat?, setting: CursorSize) -> CGFloat {
        let base: CGFloat
        if let height = systemPointerHeight, height.isFinite, height > 0 {
            base = height * Tokens.Cursor.systemScale
        } else {
            base = Tokens.Cursor.size
        }
        return base * CursorMotion.cursorScale(for: setting)
    }
}

/// Pure geometry for the five mark kinds.
public enum MarkGeometry {
    /// Arrow shaft and filled head from tail to tip. The shaft stops at the
    /// head's base so a round cap never pokes through the point.
    public static func arrowParts(
        from: CGPoint,
        to: CGPoint,
        headLength: CGFloat,
        headAngleDegrees: CGFloat
    ) -> (shaft: CGPath, head: CGPath) {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let distance = hypot(dx, dy)
        let shaft = CGMutablePath()
        let head = CGMutablePath()
        guard distance > 0 else { return (shaft, head) }
        let ux = dx / distance
        let uy = dy / distance
        let length = min(headLength, distance)
        let angle = headAngleDegrees * .pi / 180
        let halfWidth = length * CGFloat(tan(angle))
        let baseX = to.x - ux * length
        let baseY = to.y - uy * length
        let left = CGPoint(x: baseX - uy * halfWidth, y: baseY + ux * halfWidth)
        let right = CGPoint(x: baseX + uy * halfWidth, y: baseY - ux * halfWidth)

        shaft.move(to: from)
        shaft.addLine(to: CGPoint(x: baseX, y: baseY))
        head.move(to: to)
        head.addLine(to: left)
        head.addLine(to: right)
        head.closeSubpath()
        return (shaft, head)
    }

    /// The whole arrow as one path: shaft plus head.
    public static func arrowPath(
        from: CGPoint,
        to: CGPoint,
        headLength: CGFloat,
        headAngleDegrees: CGFloat
    ) -> CGPath {
        let parts = arrowParts(from: from, to: to, headLength: headLength, headAngleDegrees: headAngleDegrees)
        let path = CGMutablePath()
        path.addPath(parts.shaft)
        path.addPath(parts.head)
        return path
    }

    /// The rect spanned by two corners, given at least `minimum` in each
    /// direction so a straight drag still draws a visible line.
    public static func rect(
        from at: CGPoint,
        to: CGPoint?,
        fallbackSpan: CGFloat = Tokens.Marks.defaultSpan,
        minimum: CGFloat = 0
    ) -> CGRect {
        guard let to else {
            return CGRect(
                x: at.x - fallbackSpan / 2,
                y: at.y - fallbackSpan / 2,
                width: fallbackSpan,
                height: fallbackSpan
            )
        }
        let minX = min(at.x, to.x)
        let minY = min(at.y, to.y)
        let width = max(abs(to.x - at.x), minimum)
        let height = max(abs(to.y - at.y), minimum)
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    /// A circle centred on `at` with `to` on its edge, or the fallback span
    /// when no edge point was given.
    public static func circleRect(
        center at: CGPoint,
        edge: CGPoint?,
        fallbackSpan: CGFloat = Tokens.Marks.defaultSpan,
        minimumRadius: CGFloat = 0
    ) -> CGRect {
        let rawRadius: CGFloat
        if let edge {
            rawRadius = hypot(edge.x - at.x, edge.y - at.y)
        } else {
            rawRadius = fallbackSpan / 2
        }
        let radius = max(rawRadius, minimumRadius)
        return CGRect(
            x: at.x - radius,
            y: at.y - radius,
            width: radius * 2,
            height: radius * 2
        )
    }
}
