import CoreGraphics
import Design
import Foundation
import Shared

/// Flash's own pointer: a compact, softly rounded triangular arrowhead. A
/// straight left edge and a 45° leading edge meet at a sharp tip, and the
/// base is cut in a shallow chevron, so it reads as an arrow rather than a
/// triangle without needing a tail. The tip is the hotspot and sits exactly at
/// `origin`, so drawing the pointer at a target puts the tip on the target
/// point. The other three corners are rounded with true circular fillets.
public enum CursorShape {
    /// A vertex in a unit box whose height is the pointer size (y grows
    /// downward), with its fillet as a fraction of the size.
    struct Vertex {
        let point: CGPoint
        let radius: CGFloat
    }

    /// Clockwise from the tip. The foot and the wing sit at equal distances
    /// from the tip, mirrored across the arrow's axis (22.5° from vertical),
    /// and the chevron's inner corner sits on that axis.
    static let vertices: [Vertex] = [
        Vertex(point: CGPoint(x: 0, y: 0), radius: 0),            // tip: the hotspot
        Vertex(point: CGPoint(x: 0, y: 0.92), radius: 0.05),      // foot of the left edge
        Vertex(point: CGPoint(x: 0.237, y: 0.573), radius: 0.04), // chevron's inner corner
        Vertex(point: CGPoint(x: 0.65, y: 0.65), radius: 0.05),   // wing
    ]

    /// The hotspot for a pointer drawn at `origin`: the tip itself.
    public static func hotspot(origin: CGPoint = .zero) -> CGPoint {
        origin
    }

    /// The pointer's fill outline in local points; `size` is its height. The
    /// border and shadow are drawn around it, outside this path.
    public static func path(size: CGFloat, origin: CGPoint = .zero) -> CGPath {
        let side = max(size, 0)
        let path = CGMutablePath()
        guard side > 0 else { return path }
        let points = vertices.map { vertex in
            CGPoint(x: origin.x + vertex.point.x * side, y: origin.y + vertex.point.y * side)
        }
        // The tip stays a true point; each other corner is a circular arc
        // tangent to both of its edges.
        path.move(to: points[0])
        for index in 1..<points.count {
            let next = points[(index + 1) % points.count]
            path.addArc(tangent1End: points[index], tangent2End: next, radius: vertices[index].radius * side)
        }
        path.addLine(to: points[0])
        path.closeSubpath()
        return path
    }

    /// The box the shape occupies at a given cursor scale.
    public static func bounds(size: CGFloat, origin: CGPoint = .zero) -> CGRect {
        path(size: size, origin: origin).boundingBoxOfPath
    }
}

/// The pointer's size: the system arrow's height where AppKit reports it,
/// scaled by `cursor.systemScale` and the Look › cursor size setting, else the
/// `cursor.size` token.
public enum CursorMetrics {
    public static func side(systemPointerHeight: CGFloat?, setting: CursorSize) -> CGFloat {
        let base: CGFloat
        if let height = systemPointerHeight, height.isFinite, height > 0 {
            base = min(height * Tokens.Cursor.systemScale, 10)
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
