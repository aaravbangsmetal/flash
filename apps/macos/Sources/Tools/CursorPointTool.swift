import Foundation
import Shared

/// `cursor.point`: glide Flash's cursor to a target without acting.
@MainActor
public final class CursorPointTool: ToolHandling {
    public let name = "cursor.point"
    private let overlay: (any OverlayPresenting)?

    public init(overlay: (any OverlayPresenting)?) {
        self.overlay = overlay
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard let target = TargetParser.parse(args["target"]) else {
            return .badArguments("target must be \"#N\" or {x, y}")
        }
        var label: String?
        if let raw = args["label"] {
            guard let text = raw.stringValue else {
                return .badArguments("label must be a string")
            }
            label = text
        }
        guard let overlay else {
            return .failure(.badMessage, message: "overlay is not available")
        }
        overlay.point(at: target, label: label)
        return ToolResult(ok: true)
    }
}
