import CoreGraphics
import Design
import Foundation

/// Flash's own pointer shape: a small rounded dart whose tip sits at the
/// origin, so placing it at a target puts the tip exactly on the point. It is
/// deliberately asymmetric and rounder than the system pointer.
public enum CursorShape {
    /// Vertices in a unit box, clockwise from the tip.
    private static let vertices: [CGPoint] = [
        CGPoint(x: 0.02, y: 0.02),
        CGPoint(x: 0.92, y: 0.42),
        CGPoint(x: 0.55, y: 0.58),
        CGPoint(x: 0.68, y: 0.96),
        CGPoint(x: 0.36, y: 0.66),
    ]

    /// Rounded corners as a fraction of the shape's size.
    private static let cornerRatio: CGFloat = 0.16

    /// The outline in local points, with `size` the box the shape fits in.
    public static func path(size: CGFloat, origin: CGPoint = .zero) -> CGPath {
        let side = max(size, 0)
        let points = vertices.map { vertex in
            CGPoint(x: origin.x + vertex.x * side, y: origin.y + vertex.y * side)
        }
        guard side > 0, points.count >= 3 else {
            return CGMutablePath()
        }
        let radius = side * cornerRatio
        let count = points.count

        // Each corner becomes a quad curve between two points cut back along
        // its edges, staying inside the polygon.
        var entry: [CGPoint] = []
        var exit: [CGPoint] = []
        entry.reserveCapacity(count)
        exit.reserveCapacity(count)
        for index in 0..<count {
            let previous = points[(index + count - 1) % count]
            let corner = points[index]
            let next = points[(index + 1) % count]
            let toPrevious = unitVector(from: corner, to: previous)
            let toNext = unitVector(from: corner, to: next)
            let cut = min(
                radius,
                distance(corner, previous) / 2,
                distance(corner, next) / 2
            )
            entry.append(
                CGPoint(x: corner.x + toPrevious.x * cut, y: corner.y + toPrevious.y * cut)
            )
            exit.append(
                CGPoint(x: corner.x + toNext.x * cut, y: corner.y + toNext.y * cut)
            )
        }

        let path = CGMutablePath()
        path.move(to: exit[count - 1])
        for index in 0..<count {
            path.addLine(to: entry[index])
            path.addQuadCurve(to: exit[index], control: points[index])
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

/// Pure geometry for the five mark kinds.
public enum MarkGeometry {
    /// Arrow shaft and head from tail to tip.
    public static func arrowPath(
        from: CGPoint,
        to: CGPoint,
        headLength: CGFloat,
        headAngleDegrees: CGFloat
    ) -> CGPath {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let distance = hypot(dx, dy)
        let path = CGMutablePath()
        guard distance > 0 else { return path }
        let ux = dx / distance
        let uy = dy / distance
        let head = min(headLength, distance)
        let angle = headAngleDegrees * .pi / 180
        let halfWidth = head * CGFloat(tan(angle))
        let baseX = to.x - ux * head
        let baseY = to.y - uy * head
        let left = CGPoint(x: baseX - uy * halfWidth, y: baseY + ux * halfWidth)
        let right = CGPoint(x: baseX + uy * halfWidth, y: baseY - ux * halfWidth)

        path.move(to: from)
        path.addLine(to: to)
        path.move(to: left)
        path.addLine(to: to)
        path.addLine(to: right)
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
