import Foundation
import Shared

/// `draw.mark`: add an arrow, circle, box, highlight or text mark to the overlay.
@MainActor
public final class DrawMarkTool: ToolHandling {
    public let name = "draw.mark"
    private let overlay: (any OverlayPresenting)?

    public init(overlay: (any OverlayPresenting)?) {
        self.overlay = overlay
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard let id = args["id"]?.stringValue, !id.isEmpty else {
            return .badArguments("id must be a non-empty string")
        }
        guard let rawKind = args["kind"]?.stringValue, let kind = DrawKind(rawValue: rawKind) else {
            return .badArguments("kind must be arrow, circle, box, highlight or text")
        }
        guard let at = TargetParser.parse(args["at"]) else {
            return .badArguments("at must be \"#N\" or {x, y}")
        }
        var to: ScreenTarget?
        if args["to"] != nil {
            guard let parsed = TargetParser.parse(args["to"]) else {
                return .badArguments("to must be \"#N\" or {x, y}")
            }
            to = parsed
        }
        var text: String?
        if let raw = args["text"] {
            guard let value = raw.stringValue else {
                return .badArguments("text must be a string")
            }
            text = value
        }
        let style: DrawStyle?
        do {
            style = try DrawStyleParser.parse(args["style"])
        } catch {
            return .badArguments("style must be {size: s|m|l|xl, color: <system colour name>}")
        }
        guard let overlay else {
            return .failure(.badMessage, message: "overlay is not available")
        }
        overlay.mark(DrawMark(id: id, kind: kind, at: at, to: to, text: text, style: style))
        return ToolResult(ok: true)
    }
}
