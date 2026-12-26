import CoreGraphics
import Foundation

/// Where synthetic events go. Injectable so checks can verify event order and
/// pointer restoration without ever posting a real event.
@MainActor
public protocol InputPosting: AnyObject {
    var pointerLocation: CGPoint { get }
    func warpPointer(to point: CGPoint)
    func post(_ event: CGEvent)
}

@MainActor
public final class SystemInputPosting: InputPosting {
    public init() {}

    public var pointerLocation: CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    public func warpPointer(to point: CGPoint) {
        _ = CGWarpMouseCursorPosition(point)
        _ = CGAssociateMouseAndMouseCursorPosition(1)
    }

    public func post(_ event: CGEvent) {
        event.post(tap: .cghidEventTap)
    }
}

/// Synthetic click, typing, keys and scrolling. Every pointer-moving action
/// puts the user's pointer back where it was.
@MainActor
public struct InputDriver {
    private let poster: any InputPosting

    public init(poster: any InputPosting) {
        self.poster = poster
    }

    /// Moves the real pointer to `point` and leaves it there.
    public func move(to point: CGPoint) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        poster.warpPointer(to: point)
        if let event = InputEventFactory.moveEvent(to: point) {
            poster.post(event)
        }
        return true
    }

    public func click(at point: CGPoint, button: PointerButton, count: Int) -> Bool {
        let events = InputEventFactory.clickEvents(at: point, button: button, count: count)
        guard !events.isEmpty else { return false }
        let original = poster.pointerLocation
        poster.warpPointer(to: point)
        defer { poster.warpPointer(to: original) }
        for event in events {
            poster.post(event)
        }
        return true
    }

    public func scroll(at point: CGPoint?, dx: Double, dy: Double) -> Bool {
        let target = point ?? poster.pointerLocation
        guard let event = InputEventFactory.scrollEvent(at: target, dx: dx, dy: dy) else {
            return false
        }
        if let point {
            let original = poster.pointerLocation
            poster.warpPointer(to: point)
            defer { poster.warpPointer(to: original) }
            poster.post(event)
        } else {
            poster.post(event)
        }
        return true
    }

    public func type(_ text: String) -> Bool {
        for event in InputEventFactory.unicodeEvents(for: text) {
            poster.post(event)
        }
        return true
    }

    public func keys(_ combo: KeyCombo) -> Bool {
        let events = InputEventFactory.keyEvents(for: combo)
        guard !events.isEmpty else { return false }
        for event in events {
            poster.post(event)
        }
        return true
    }

    /// A takeover drag: the real pointer goes down at `from`, drags to `to`
    /// and stays there. Unlike click and scroll it never puts the pointer
    /// back; real user input stops the run instead.
    public func drag(from: CGPoint, to: CGPoint) -> Bool {
        let events = InputEventFactory.dragEvents(from: from, to: to)
        guard !events.isEmpty else { return false }
        poster.warpPointer(to: from)
        for event in events {
            poster.post(event)
        }
        return true
    }
}
