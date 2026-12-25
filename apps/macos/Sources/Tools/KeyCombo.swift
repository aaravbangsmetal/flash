import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// A parsed `ui.keys` combo such as "cmd+shift+t". Pure so checks can verify
/// parsing and event flags without posting anything.
public struct KeyCombo: Equatable, Sendable {
    public let keyCode: CGKeyCode
    public let flags: CGEventFlags
    /// The canonical key token, e.g. "t" or "return".
    public let key: String

    public init(keyCode: CGKeyCode, flags: CGEventFlags, key: String) {
        self.keyCode = keyCode
        self.flags = flags
        self.key = key
    }

    public init?(parsing text: String) {
        let parts = text
            .split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard !parts.isEmpty else { return nil }
        var flags: CGEventFlags = []
        var keyToken: String?
        for part in parts {
            guard !part.isEmpty else { return nil }
            if let flag = Self.modifierFlags[part] {
                flags.insert(flag)
            } else if keyToken == nil {
                keyToken = part
            } else {
                return nil
            }
        }
        guard let keyToken, let code = Self.keyCode(for: keyToken) else { return nil }
        self.init(keyCode: code, flags: flags, key: keyToken)
    }

    private static let modifierFlags: [String: CGEventFlags] = [
        "cmd": .maskCommand,
        "command": .maskCommand,
        "⌘": .maskCommand,
        "shift": .maskShift,
        "⇧": .maskShift,
        "opt": .maskAlternate,
        "option": .maskAlternate,
        "alt": .maskAlternate,
        "⌥": .maskAlternate,
        "ctrl": .maskControl,
        "control": .maskControl,
        "⌃": .maskControl,
        "fn": .maskSecondaryFn,
        "function": .maskSecondaryFn,
    ]

    /// Virtual key codes for the standard ANSI layout, from Carbon's system
    /// constants. Named keys cover navigation and function keys.
    static func keyCode(for token: String) -> CGKeyCode? {
        switch token {
        case "a": CGKeyCode(kVK_ANSI_A)
        case "s": CGKeyCode(kVK_ANSI_S)
        case "d": CGKeyCode(kVK_ANSI_D)
        case "f": CGKeyCode(kVK_ANSI_F)
        case "h": CGKeyCode(kVK_ANSI_H)
        case "g": CGKeyCode(kVK_ANSI_G)
        case "z": CGKeyCode(kVK_ANSI_Z)
        case "x": CGKeyCode(kVK_ANSI_X)
        case "c": CGKeyCode(kVK_ANSI_C)
        case "v": CGKeyCode(kVK_ANSI_V)
        case "b": CGKeyCode(kVK_ANSI_B)
        case "q": CGKeyCode(kVK_ANSI_Q)
        case "w": CGKeyCode(kVK_ANSI_W)
        case "e": CGKeyCode(kVK_ANSI_E)
        case "r": CGKeyCode(kVK_ANSI_R)
        case "y": CGKeyCode(kVK_ANSI_Y)
        case "t": CGKeyCode(kVK_ANSI_T)
        case "o": CGKeyCode(kVK_ANSI_O)
        case "u": CGKeyCode(kVK_ANSI_U)
        case "i": CGKeyCode(kVK_ANSI_I)
        case "p": CGKeyCode(kVK_ANSI_P)
        case "l": CGKeyCode(kVK_ANSI_L)
        case "j": CGKeyCode(kVK_ANSI_J)
        case "k": CGKeyCode(kVK_ANSI_K)
        case "n": CGKeyCode(kVK_ANSI_N)
        case "m": CGKeyCode(kVK_ANSI_M)
        case "0": CGKeyCode(kVK_ANSI_0)
        case "1": CGKeyCode(kVK_ANSI_1)
        case "2": CGKeyCode(kVK_ANSI_2)
        case "3": CGKeyCode(kVK_ANSI_3)
        case "4": CGKeyCode(kVK_ANSI_4)
        case "5": CGKeyCode(kVK_ANSI_5)
        case "6": CGKeyCode(kVK_ANSI_6)
        case "7": CGKeyCode(kVK_ANSI_7)
        case "8": CGKeyCode(kVK_ANSI_8)
        case "9": CGKeyCode(kVK_ANSI_9)
        case "-": CGKeyCode(kVK_ANSI_Minus)
        case "=": CGKeyCode(kVK_ANSI_Equal)
        case "[": CGKeyCode(kVK_ANSI_LeftBracket)
        case "]": CGKeyCode(kVK_ANSI_RightBracket)
        case "\\": CGKeyCode(kVK_ANSI_Backslash)
        case ";": CGKeyCode(kVK_ANSI_Semicolon)
        case "'": CGKeyCode(kVK_ANSI_Quote)
        case ",": CGKeyCode(kVK_ANSI_Comma)
        case ".": CGKeyCode(kVK_ANSI_Period)
        case "/": CGKeyCode(kVK_ANSI_Slash)
        case "`": CGKeyCode(kVK_ANSI_Grave)
        case "return", "enter": CGKeyCode(kVK_Return)
        case "tab": CGKeyCode(kVK_Tab)
        case "space": CGKeyCode(kVK_Space)
        case "delete", "backspace": CGKeyCode(kVK_Delete)
        case "forwarddelete", "forward-delete": CGKeyCode(kVK_ForwardDelete)
        case "escape", "esc": CGKeyCode(kVK_Escape)
        case "left", "arrowleft": CGKeyCode(kVK_LeftArrow)
        case "right", "arrowright": CGKeyCode(kVK_RightArrow)
        case "up", "arrowup": CGKeyCode(kVK_UpArrow)
        case "down", "arrowdown": CGKeyCode(kVK_DownArrow)
        case "home": CGKeyCode(kVK_Home)
        case "end": CGKeyCode(kVK_End)
        case "pageup", "page-up": CGKeyCode(kVK_PageUp)
        case "pagedown", "page-down": CGKeyCode(kVK_PageDown)
        case "f1": CGKeyCode(kVK_F1)
        case "f2": CGKeyCode(kVK_F2)
        case "f3": CGKeyCode(kVK_F3)
        case "f4": CGKeyCode(kVK_F4)
        case "f5": CGKeyCode(kVK_F5)
        case "f6": CGKeyCode(kVK_F6)
        case "f7": CGKeyCode(kVK_F7)
        case "f8": CGKeyCode(kVK_F8)
        case "f9": CGKeyCode(kVK_F9)
        case "f10": CGKeyCode(kVK_F10)
        case "f11": CGKeyCode(kVK_F11)
        case "f12": CGKeyCode(kVK_F12)
        default: nil
        }
    }
}
