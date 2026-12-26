import Foundation
import Shared

/// `draw.text`: show a text card on screen near a target or Flash's cursor.
@MainActor
public final class DrawTextTool: ToolHandling {
    public let name = "draw.text"
    private let overlay: (any OverlayPresenting)?

    public init(overlay: (any OverlayPresenting)?) {
        self.overlay = overlay
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard let text = args["text"]?.stringValue else {
            return .badArguments("text must be a string")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .badArguments("text must not be empty")
        }
        var target: ScreenTarget?
        if args["at"] != nil {
            guard let parsed = TargetParser.parse(args["at"]) else {
                return .badArguments("at must be \"#N\" or {x, y}")
            }
            target = parsed
        }
        var size = TextSize.medium
        if let raw = args["size"] {
            guard let value = raw.stringValue, let parsed = TextSize(rawValue: value) else {
                return .badArguments("size must be s, m, l or xl")
            }
            size = parsed
        }
        var pinned = false
        if let raw = args["pinned"] {
            guard let value = raw.boolValue else {
                return .badArguments("pinned must be a boolean")
            }
            pinned = value
        }
        guard let overlay else {
            return .failure(.badMessage, message: "overlay is not available")
        }
        overlay.showText(trimmed, near: target, size: size, pinned: pinned)
        return ToolResult(ok: true)
    }
}
