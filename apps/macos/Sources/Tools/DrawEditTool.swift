import Foundation
import Shared

/// `draw.edit`: restyle or move an existing mark.
@MainActor
public final class DrawEditTool: ToolHandling {
    public let name = "draw.edit"
    private let overlay: (any OverlayPresenting)?

    public init(overlay: (any OverlayPresenting)?) {
        self.overlay = overlay
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard let id = args["id"]?.stringValue, !id.isEmpty else {
            return .badArguments("id must be a non-empty string")
        }
        let style: DrawStyle?
        do {
            style = try DrawStyleParser.parse(args["style"])
        } catch {
            return .badArguments("style must be {size: s|m|l|xl, color: <system colour name>}")
        }
        var at: ScreenTarget?
        if args["at"] != nil {
            guard let parsed = TargetParser.parse(args["at"]) else {
                return .badArguments("at must be \"#N\" or {x, y}")
            }
            at = parsed
        }
        guard let overlay else {
            return .failure(.badMessage, message: "overlay is not available")
        }
        overlay.edit(id: id, style: style, at: at)
        return ToolResult(ok: true)
    }
}
