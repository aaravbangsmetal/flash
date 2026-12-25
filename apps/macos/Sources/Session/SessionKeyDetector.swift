import Foundation

/// The modifier keys the session key detectors care about. Caps Lock, numeric
/// pad and help are ignored: they are not held modifiers for a tap.
public struct ModifierSet: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let control = ModifierSet(rawValue: 1 << 0)
    public static let option = ModifierSet(rawValue: 1 << 1)
    public static let shift = ModifierSet(rawValue: 1 << 2)
    public static let command = ModifierSet(rawValue: 1 << 3)
    public static let function = ModifierSet(rawValue: 1 << 4)

    static let other: ModifierSet = [.shift, .command, .function]
}

public enum KeyCode {
    public static let escape: UInt16 = 53
}

/// One flag or key event, independent of AppKit so the detectors are pure.
public struct KeyInputEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case flagsChanged(ModifierSet)
        case keyDown(keyCode: UInt16, isRepeat: Bool)
        case keyUp(keyCode: UInt16)
    }

    public var kind: Kind
    public var time: TimeInterval

    public init(kind: Kind, time: TimeInterval) {
        self.kind = kind
        self.time = time
    }

    public static func flags(_ modifiers: ModifierSet, at time: TimeInterval) -> KeyInputEvent {
        KeyInputEvent(kind: .flagsChanged(modifiers), time: time)
    }

    public static func keyDown(
        _ keyCode: UInt16,
        isRepeat: Bool = false,
        at time: TimeInterval
    ) -> KeyInputEvent {
        KeyInputEvent(kind: .keyDown(keyCode: keyCode, isRepeat: isRepeat), time: time)
    }

    public static func keyUp(_ keyCode: UInt16, at time: TimeInterval) -> KeyInputEvent {
        KeyInputEvent(kind: .keyUp(keyCode: keyCode), time: time)
    }
}

public enum SessionKeyAction: Equatable, Sendable {
    case start
    case stop
    case muteToggle
}

/// A ⌃⌥ tap is both modifiers down and then both up with no other key or
/// modifier in between. A shortcut such as ⌃⌥C cancels the gesture.
public struct ControlOptionTapDetector: Sendable {
    private enum State: Sendable {
        case idle
        case bothDown
        case releasing
        case cancelled
    }

    private var state: State = .idle
    private var previous: ModifierSet = []

    public init() {}

    public mutating func reset() {
        state = .idle
    }

    public mutating func handle(_ event: KeyInputEvent) -> Bool {
        switch event.kind {
        case .flagsChanged(let flags):
            return handleFlags(flags)
        case .keyDown, .keyUp:
            if state == .bothDown || state == .releasing {
                state = .cancelled
            }
            return false
        }
    }

    private mutating func handleFlags(_ flags: ModifierSet) -> Bool {
        let control = flags.contains(.control)
        let option = flags.contains(.option)
        let other = !flags.intersection(.other).isEmpty
        let both = control && option && !other
        let wasBoth = previous.contains(.control) && previous.contains(.option)
        previous = flags

        switch state {
        case .idle:
            if other && (control || option) {
                state = .cancelled
            } else if both && !wasBoth {
                state = .bothDown
            }
            return false
        case .bothDown:
            if other {
                state = .cancelled
            } else if both {
                // Still held.
            } else if control || option {
                state = .releasing
            } else {
                state = .idle
                return true
            }
            return false
        case .releasing:
            if other {
                state = .cancelled
            } else if both {
                state = .bothDown
            } else if !control && !option {
                state = .idle
                return true
            }
            return false
        case .cancelled:
            if !control && !option {
                state = .idle
            }
            return false
        }
    }
}

/// Two Esc presses within the token window. Key repeats and key-up events do
/// not count, and any other key press starts a fresh window.
public struct EscapeEscapeDetector: Sendable {
    public let window: TimeInterval
    private var firstEscapeTime: TimeInterval?
    private var modifiers: ModifierSet = []

    public init(window: TimeInterval = 0.5) {
        self.window = window
    }

    public mutating func reset() {
        firstEscapeTime = nil
    }

    public mutating func handle(_ event: KeyInputEvent) -> Bool {
        switch event.kind {
        case .flagsChanged(let flags):
            modifiers = flags
            return false
        case .keyUp:
            return false
        case .keyDown(let keyCode, let isRepeat):
            if keyCode == KeyCode.escape {
                if isRepeat {
                    return false
                }
                guard modifiers.isEmpty else {
                    firstEscapeTime = nil
                    return false
                }
                if let first = firstEscapeTime,
                   event.time >= first,
                   event.time - first <= window {
                    firstEscapeTime = nil
                    return true
                }
                firstEscapeTime = event.time
                return false
            }
            firstEscapeTime = nil
            return false
        }
    }
}

/// Maps the two detectors to session actions. A single Esc produces no action,
/// so the event reaches the app the user is in.
public struct SessionKeyRouter: Sendable {
    public private(set) var isActive: Bool
    private var tapDetector = ControlOptionTapDetector()
    private var escapeDetector: EscapeEscapeDetector

    public init(isActive: Bool = false, escapeWindow: TimeInterval = 0.5) {
        self.isActive = isActive
        self.escapeDetector = EscapeEscapeDetector(window: escapeWindow)
    }

    public mutating func handle(_ event: KeyInputEvent) -> SessionKeyAction? {
        let tapped = tapDetector.handle(event)
        let doubleEscape = escapeDetector.handle(event)

        if tapped {
            if isActive {
                return .muteToggle
            }
            isActive = true
            return .start
        }
        if doubleEscape, isActive {
            isActive = false
            return .stop
        }
        return nil
    }

    public mutating func sessionDidStart() {
        isActive = true
        tapDetector.reset()
        escapeDetector.reset()
    }

    public mutating func sessionDidStop() {
        isActive = false
        tapDetector.reset()
        escapeDetector.reset()
    }
}
