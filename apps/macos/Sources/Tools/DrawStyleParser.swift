import Foundation
import Shared

public enum DrawStyleError: Error, Equatable {
    case notAnObject
    case badSize
    case badColor
}

/// Parses draw `style`. Only the protocol's size words and system colour names
/// are accepted; raw colour values are never allowed (docs/protocol.md › Tools).
public enum DrawStyleParser {
    public static let systemColorNames: Set<String> = [
        "red", "orange", "yellow", "green", "mint", "teal", "cyan", "blue",
        "indigo", "purple", "pink", "brown", "gray", "primary", "secondary", "accent",
    ]

    public static func parse(_ value: JSONValue?) throws -> DrawStyle? {
        guard let value else { return nil }
        if case .null = value { return nil }
        guard let object = value.objectValue else { throw DrawStyleError.notAnObject }
        var size = TextSize.medium
        if let rawSize = object["size"] {
            guard let text = rawSize.stringValue, let parsed = TextSize(rawValue: text) else {
                throw DrawStyleError.badSize
            }
            size = parsed
        }
        var color = "accent"
        if let rawColor = object["color"] {
            guard let text = rawColor.stringValue else { throw DrawStyleError.badColor }
            let normalized = text.lowercased()
            guard systemColorNames.contains(normalized) else { throw DrawStyleError.badColor }
            color = normalized
        }
        return DrawStyle(size: size, color: color)
    }
}
