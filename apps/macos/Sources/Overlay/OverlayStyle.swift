import AppKit
import Design
import Shared
import SwiftUI

/// The system colours a draw style may name. Anything else, including raw hex
/// or RGB values, falls back to the accent colour (docs/protocol.md › Tools).
public enum SystemColorName: String, CaseIterable, Sendable {
    case accent
    case primary
    case secondary
    case red
    case orange
    case yellow
    case green
    case mint
    case teal
    case cyan
    case blue
    case indigo
    case purple
    case pink
    case brown
    case gray

    public static func normalized(_ raw: String?) -> SystemColorName {
        guard let raw else { return .accent }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return SystemColorName(rawValue: trimmed) ?? .accent
    }

    public var color: Color {
        switch self {
        case .accent:
            return Color.accentColor
        case .primary:
            return Color.primary
        case .secondary:
            return Color.secondary
        case .red:
            return Color(nsColor: .systemRed)
        case .orange:
            return Color(nsColor: .systemOrange)
        case .yellow:
            return Color(nsColor: .systemYellow)
        case .green:
            return Color(nsColor: .systemGreen)
        case .mint:
            return Color(nsColor: .systemMint)
        case .teal:
            return Color(nsColor: .systemTeal)
        case .cyan:
            return Color(nsColor: .systemCyan)
        case .blue:
            return Color(nsColor: .systemBlue)
        case .indigo:
            return Color(nsColor: .systemIndigo)
        case .purple:
            return Color(nsColor: .systemPurple)
        case .pink:
            return Color(nsColor: .systemPink)
        case .brown:
            return Color(nsColor: .systemBrown)
        case .gray:
            return Color(nsColor: .systemGray)
        }
    }
}

public extension DrawStyle {
    /// The default style when a tool omits one.
    static let overlayDefault = DrawStyle(size: .medium, color: SystemColorName.accent.rawValue)

    /// A style with its colour checked against system colour names. Raw
    /// values never reach the renderer.
    var normalized: DrawStyle {
        DrawStyle(size: size, color: SystemColorName.normalized(color).rawValue)
    }

    var systemColor: SystemColorName {
        SystemColorName.normalized(color)
    }
}

public enum OverlayStyle {
    /// Text style for each `TextSize`, so type follows Dynamic Type.
    public static func textStyle(for size: TextSize) -> Font.TextStyle {
        switch size {
        case .small:
            return .callout
        case .medium:
            return .body
        case .large:
            return .title3
        case .extraLarge:
            return .title
        }
    }

    public static func font(for size: TextSize) -> Font {
        .system(textStyle(for: size))
    }

    /// Strokes get heavier when Increase Contrast is on.
    public static func contrastScale(increased: Bool) -> CGFloat {
        increased ? Tokens.Marks.increasedContrastScale : 1
    }
}
