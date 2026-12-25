import Foundation

/// One key event as typed input sees it, independent of AppKit so recorded
/// sequences replay in checks without a keyboard or an event tap.
public struct TypedKeyEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case keyDown(keyCode: UInt16, characters: String, isRepeat: Bool)
        case keyUp(keyCode: UInt16)
    }

    public var kind: Kind
    public var modifiers: ModifierSet

    public init(kind: Kind, modifiers: ModifierSet = []) {
        self.kind = kind
        self.modifiers = modifiers
    }

    public static func keyDown(
        _ keyCode: UInt16,
        characters: String = "",
        modifiers: ModifierSet = [],
        isRepeat: Bool = false
    ) -> TypedKeyEvent {
        TypedKeyEvent(
            kind: .keyDown(keyCode: keyCode, characters: characters, isRepeat: isRepeat),
            modifiers: modifiers
        )
    }

    public static func keyUp(_ keyCode: UInt16, modifiers: ModifierSet = []) -> TypedKeyEvent {
        TypedKeyEvent(kind: .keyUp(keyCode: keyCode), modifiers: modifiers)
    }
}

/// What typed input asks the caller to do with one key event.
public enum TypedInputAction: Equatable, Sendable {
    /// Not typed text: the event reaches the frontmost app unchanged.
    case pass
    /// Swallowed, with nothing to send to the core.
    case consume
    /// The composing text changed: send `user.partial` with the new text.
    case partial(String)
    /// Return sent the turn: send `user.final` with the text.
    case send(String)
}

public enum TypedKeyCode {
    public static let returnKey: UInt16 = 36
    public static let keypadEnter: UInt16 = 76
    public static let delete: UInt16 = 51
    public static let forwardDelete: UInt16 = 117
    public static let escape: UInt16 = 53
    public static let tab: UInt16 = 48
}

/// The pure typed-input state machine: it composes printable keys into text
/// and turns Return into a send. Shortcuts, navigation keys and Escape pass
/// through to the frontmost app. It remembers which keys it swallowed so
/// their key-up events are swallowed too.
public struct TypedInputMachine: Sendable {
    public private(set) var text = ""
    private var swallowed: Set<UInt16> = []

    private static let shortcutModifiers: ModifierSet = [.command, .control, .function]
    private static let navigationKeys: Set<UInt16> = [
        TypedKeyCode.tab, 115, 116, 119, 121, 123, 124, 125, 126,
    ]

    public init() {}

    public mutating func reset() {
        text = ""
        swallowed.removeAll()
    }

    public mutating func handle(_ event: TypedKeyEvent) -> TypedInputAction {
        switch event.kind {
        case .keyUp(let keyCode):
            return swallowed.remove(keyCode) == nil ? .pass : .consume
        case .keyDown(let keyCode, let characters, let isRepeat):
            if !event.modifiers.intersection(Self.shortcutModifiers).isEmpty {
                return .pass
            }
            if keyCode == TypedKeyCode.escape || Self.navigationKeys.contains(keyCode) {
                return .pass
            }
            if keyCode == TypedKeyCode.returnKey || keyCode == TypedKeyCode.keypadEnter {
                swallowed.insert(keyCode)
                guard !isRepeat else { return .consume }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return .consume }
                let turn = text
                text = ""
                return .send(turn)
            }
            if keyCode == TypedKeyCode.delete || keyCode == TypedKeyCode.forwardDelete {
                swallowed.insert(keyCode)
                guard !text.isEmpty else { return .consume }
                text.removeLast()
                return .partial(text)
            }
            guard Self.isPrintable(characters) else { return .pass }
            swallowed.insert(keyCode)
            text.append(characters)
            return .partial(text)
        }
    }

    private static func isPrintable(_ characters: String) -> Bool {
        guard !characters.isEmpty else { return false }
        return characters.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
        }
    }
}
