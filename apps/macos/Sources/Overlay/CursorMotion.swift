import CoreGraphics
import Design
import Foundation
import Shared

/// A curved cursor flight: a quadratic Bézier from start to target with a
/// gentle bow, timed from the tokens by distance travelled.
public struct FlightPath: Equatable, Sendable {
    public let from: CGPoint
    public let to: CGPoint
    public let control: CGPoint
    public let duration: TimeInterval
    public let distance: CGFloat

    public init(from: CGPoint, to: CGPoint) {
        self.from = from
        self.to = to
        let dx = to.x - from.x
        let dy = to.y - from.y
        let distance = hypot(dx, dy)
        self.distance = distance
        self.duration = CursorMotion.flightDuration(distance: distance)

        guard distance > 0 else {
            self.control = from
            return
        }
        // Bow sideways from the straight line, lifting toward the top of the
        // screen so the arc feels like a gentle hop rather than a drag.
        var nx = -dy / distance
        var ny = dx / distance
        if ny > 0 {
            nx = -nx
            ny = -ny
        }
        let bow = min(distance * Tokens.Cursor.flightBow, Tokens.Cursor.flightBowMax)
        self.control = CGPoint(
            x: (from.x + to.x) / 2 + nx * bow,
            y: (from.y + to.y) / 2 + ny * bow
        )
    }

    /// The point along the curve at eased `progress` in 0...1.
    public func point(at progress: Double) -> CGPoint {
        let p = motionClamp(progress)
        let t = MotionCurve.smooth(p)
        let u = 1 - t
        return CGPoint(
            x: u * u * from.x + 2 * u * t * control.x + t * t * to.x,
            y: u * u * from.y + 2 * u * t * control.y + t * t * to.y
        )
    }
}

/// A cursor frame while travelling.
public struct CursorFrame: Equatable, Sendable {
    public let point: CGPoint
    public let opacity: Double
    public let finished: Bool

    public init(point: CGPoint, opacity: Double, finished: Bool) {
        self.point = point
        self.opacity = opacity
        self.finished = finished
    }
}

/// How the cursor reaches a target: a curved flight, or a cross-fade when
/// Reduce Motion is on.
public enum CursorTravel: Equatable, Sendable {
    case fly(FlightPath)
    case fade(from: CGPoint, to: CGPoint, duration: TimeInterval)

    public var destination: CGPoint {
        switch self {
        case .fly(let path):
            return path.to
        case .fade(_, let to, _):
            return to
        }
    }

    public var duration: TimeInterval {
        switch self {
        case .fly(let path):
            return path.duration
        case .fade(_, _, let duration):
            return duration
        }
    }

    /// The cursor at `progress` (0...1) of the travel.
    public func frame(at progress: Double) -> CursorFrame {
        let p = motionClamp(progress)
        // Date arithmetic can land a hair under the exact end time; treat
        // that as arrived so a travel never lingers unfinished.
        guard p < 1 - 1e-9 else {
            return CursorFrame(point: destination, opacity: 1, finished: true)
        }
        switch self {
        case .fly(let path):
            return CursorFrame(point: path.point(at: p), opacity: 1, finished: false)
        case .fade(let from, let to, _):
            // Cross-fade in place: fade out at the old point, then fade in at
            // the new one without the cursor sliding across the screen.
            if p < 0.5 {
                return CursorFrame(point: from, opacity: 1 - p * 2, finished: false)
            }
            return CursorFrame(point: to, opacity: (p - 0.5) * 2, finished: false)
        }
    }

    public func frame(elapsed: TimeInterval) -> CursorFrame {
        guard duration > 0 else {
            return CursorFrame(point: destination, opacity: 1, finished: true)
        }
        return frame(at: elapsed / duration)
    }
}

/// A click ripple's size and opacity at one moment.
public struct RippleFrame: Equatable, Sendable {
    public let diameter: CGFloat
    public let opacity: Double
    public let finished: Bool

    public init(diameter: CGFloat, opacity: Double, finished: Bool) {
        self.diameter = diameter
        self.opacity = opacity
        self.finished = finished
    }
}

public enum MotionCurve {
    /// Smooth ease-in-out, symmetric around the midpoint.
    public static func smooth(_ t: Double) -> Double {
        let p = motionClamp(t)
        return p * p * (3 - 2 * p)
    }

    /// Fast start, soft landing, used by the click ripple.
    public static func easeOut(_ t: Double) -> Double {
        let p = motionClamp(t)
        return 1 - (1 - p) * (1 - p)
    }
}

public enum RippleMotion {
    /// The ring spreads from the cursor's own size to `rippleSize` while
    /// fading. With Reduce Motion it stays put and only fades.
    public static func frame(at progress: Double, reduceMotion: Bool) -> RippleFrame {
        let p = motionClamp(progress)
        if p >= 1 - 1e-9 {
            return RippleFrame(diameter: Tokens.Cursor.rippleSize, opacity: 0, finished: true)
        }
        let opacity = 1 - p
        if reduceMotion {
            return RippleFrame(
                diameter: Tokens.Cursor.rippleSize,
                opacity: opacity,
                finished: false
            )
        }
        let start = Tokens.Cursor.size
        let diameter = start + (Tokens.Cursor.rippleSize - start) * MotionCurve.easeOut(p)
        return RippleFrame(diameter: diameter, opacity: opacity, finished: false)
    }
}

public enum CursorMotion {
    /// Flight time scales with distance between the token floor and ceiling.
    public static func flightDuration(distance: CGFloat) -> TimeInterval {
        let span = Tokens.Cursor.flightMax - Tokens.Cursor.flightMin
        let fraction = min(max(distance, 0) / Tokens.Cursor.flightDistance, 1)
        return Tokens.Cursor.flightMin + span * TimeInterval(fraction)
    }

    public static func flightDuration(from: CGPoint, to: CGPoint) -> TimeInterval {
        flightDuration(distance: hypot(to.x - from.x, to.y - from.y))
    }

    public static func travel(
        from: CGPoint,
        to: CGPoint,
        reduceMotion: Bool
    ) -> CursorTravel {
        if reduceMotion {
            return .fade(from: from, to: to, duration: Tokens.Cursor.fadeDuration)
        }
        return .fly(FlightPath(from: from, to: to))
    }

    public static func cursorScale(for size: CursorSize) -> CGFloat {
        switch size {
        case .small:
            return Tokens.Cursor.smallScale
        case .medium:
            return Tokens.Cursor.mediumScale
        case .large:
            return Tokens.Cursor.largeScale
        }
    }

    public static func markScale(for size: TextSize) -> CGFloat {
        switch size {
        case .small:
            return Tokens.Marks.sizeSmallScale
        case .medium:
            return Tokens.Marks.sizeMediumScale
        case .large:
            return Tokens.Marks.sizeLargeScale
        case .extraLarge:
            return Tokens.Marks.sizeExtraLargeScale
        }
    }

    public static func markStroke(for size: TextSize) -> CGFloat {
        Tokens.Marks.stroke * markScale(for: size)
    }

    public static func arrowHeadLength(for size: TextSize) -> CGFloat {
        Tokens.Marks.arrowHeadLength * markScale(for: size)
    }
}

private func motionClamp(_ value: Double) -> Double {
    min(max(value, 0), 1)
}
