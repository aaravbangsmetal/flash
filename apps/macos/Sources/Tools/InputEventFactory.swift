import CoreGraphics
import Foundation

public enum PointerButton: String, Sendable, CaseIterable {
    case left
    case right
    case middle

    var mouseButton: CGMouseButton {
        switch self {
        case .left: .left
        case .right: .right
        case .middle: .center
        }
    }
}

/// Builds synthetic input events without posting them, so checks can verify
/// key codes, flags, click counts and unicode chunks.
public enum InputEventFactory {
    /// CGEventKeyboardSetUnicodeString caps one event at 20 UTF-16 units.
    public static let maxUnicodeChunk = 20
    /// Stamped on every event Flash synthesizes (`eventSourceUserData`) so the
    /// takeover monitor can tell Flash's own input from the user's.
    public static let syntheticMarker: Int64 = 0x464C_4153
    /// Furthest apart interpolated drag events are, in points.
    public static let dragStepDistance: CGFloat = 8
    /// Caps one drag's event count so a cross-screen drag stays small.
    public static let maxDragSteps = 24

    private static func source() -> CGEventSource? {
        CGEventSource(stateID: .hidSystemState)
    }

    private static func stamp(_ event: CGEvent) -> CGEvent {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
        return event
    }

    public static func keyEvents(for combo: KeyCombo) -> [CGEvent] {
        guard let down = CGEvent(
            keyboardEventSource: source(),
            virtualKey: combo.keyCode,
            keyDown: true
        ), let up = CGEvent(
            keyboardEventSource: source(),
            virtualKey: combo.keyCode,
            keyDown: false
        ) else { return [] }
        down.flags = combo.flags
        up.flags = combo.flags
        return [stamp(down), stamp(up)]
    }

    /// A down/up pair per 20-unit chunk, never splitting a surrogate pair.
    public static func unicodeEvents(for text: String) -> [CGEvent] {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }
        var events: [CGEvent] = []
        var index = 0
        while index < units.count {
            var end = min(index + maxUnicodeChunk, units.count)
            if end < units.count, isHighSurrogate(units[end - 1]) {
                end -= 1
            }
            let chunk = Array(units[index..<end])
            guard let down = CGEvent(
                keyboardEventSource: source(),
                virtualKey: 0,
                keyDown: true
            ), let up = CGEvent(
                keyboardEventSource: source(),
                virtualKey: 0,
                keyDown: false
            ) else { break }
            var downUnits = chunk
            var upUnits = chunk
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &downUnits)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &upUnits)
            down.flags = []
            up.flags = []
            events.append(stamp(down))
            events.append(stamp(up))
            index = end
        }
        return events
    }

    public static func moveEvent(to point: CGPoint) -> CGEvent? {
        mouseEvent(type: .mouseMoved, at: point, button: .left, clickState: 0)
    }

    public static func clickEvents(
        at point: CGPoint,
        button: PointerButton,
        count: Int
    ) -> [CGEvent] {
        let clicks = max(1, count)
        var events: [CGEvent] = []
        if let move = mouseEvent(
            type: .mouseMoved,
            at: point,
            button: button.mouseButton,
            clickState: 0
        ) {
            events.append(move)
        }
        for click in 1...clicks {
            guard let down = mouseEvent(
                type: downType(for: button),
                at: point,
                button: button.mouseButton,
                clickState: click
            ), let up = mouseEvent(
                type: upType(for: button),
                at: point,
                button: button.mouseButton,
                clickState: click
            ) else { continue }
            events.append(down)
            events.append(up)
        }
        return events
    }

    public static func mouseEvent(
        type: CGEventType,
        at point: CGPoint,
        button: CGMouseButton,
        clickState: Int
    ) -> CGEvent? {
        guard let event = CGEvent(
            mouseEventSource: source(),
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else { return nil }
        if clickState > 0 {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        }
        return stamp(event)
    }

    /// A left-button drag from `from` to `to`: the move, mouse down,
    /// interpolated drag events and the mouse up, all stamped as synthetic.
    /// A zero-length drag still posts the down and up at the same point.
    public static func dragEvents(from: CGPoint, to: CGPoint) -> [CGEvent] {
        guard from.x.isFinite, from.y.isFinite, to.x.isFinite, to.y.isFinite else { return [] }
        guard let moved = mouseEvent(type: .mouseMoved, at: from, button: .left, clickState: 0),
              let down = mouseEvent(type: .leftMouseDown, at: from, button: .left, clickState: 1),
              let up = mouseEvent(type: .leftMouseUp, at: to, button: .left, clickState: 1)
        else { return [] }
        var events: [CGEvent] = [moved, down]
        let dx = to.x - from.x
        let dy = to.y - from.y
        let distance = (dx * dx + dy * dy).squareRoot()
        if distance > 0 {
            let requested = Int((distance / dragStepDistance).rounded(.up))
            let steps = min(max(requested, 1), maxDragSteps)
            for step in 1...steps {
                let progress = CGFloat(step) / CGFloat(steps)
                let point = CGPoint(x: from.x + dx * progress, y: from.y + dy * progress)
                guard let dragged = mouseEvent(
                    type: .leftMouseDragged,
                    at: point,
                    button: .left,
                    clickState: 1
                ) else { return [] }
                events.append(dragged)
            }
        }
        events.append(up)
        return events
    }

    /// Positive `dx` and `dy` scroll right and down, matching screen coordinates;
    /// CGEvent wheel deltas point the other way.
    public static func scrollEvent(at point: CGPoint, dx: Double, dy: Double) -> CGEvent? {
        guard let event = CGEvent(
            scrollWheelEvent2Source: source(),
            units: .pixel,
            wheelCount: 2,
            wheel1: clampDelta(-dy),
            wheel2: clampDelta(-dx),
            wheel3: 0
        ) else { return nil }
        event.location = point
        return stamp(event)
    }

    static func clampDelta(_ value: Double) -> Int32 {
        guard value.isFinite else { return 0 }
        let rounded = value.rounded()
        if rounded > Double(Int32.max) { return Int32.max }
        if rounded < Double(Int32.min) { return Int32.min }
        return Int32(rounded)
    }

    private static func isHighSurrogate(_ unit: UInt16) -> Bool {
        (0xD800...0xDBFF).contains(unit)
    }

    private static func downType(for button: PointerButton) -> CGEventType {
        switch button {
        case .left: .leftMouseDown
        case .right: .rightMouseDown
        case .middle: .otherMouseDown
        }
    }

    private static func upType(for button: PointerButton) -> CGEventType {
        switch button {
        case .left: .leftMouseUp
        case .right: .rightMouseUp
        case .middle: .otherMouseUp
        }
    }
}
