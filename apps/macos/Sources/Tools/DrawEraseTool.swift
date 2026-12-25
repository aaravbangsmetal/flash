import Foundation
import Shared

/// `draw.erase`: erase one mark by id, or every mark with "all".
@MainActor
public final class DrawEraseTool: ToolHandling {
    public let name = "draw.erase"
    private let overlay: (any OverlayPresenting)?

    public init(overlay: (any OverlayPresenting)?) {
        self.overlay = overlay
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard let id = args["id"]?.stringValue, !id.isEmpty else {
            return .badArguments("id must be a non-empty string")
        }
        guard let overlay else {
            return .failure(.badMessage, message: "overlay is not available")
        }
        overlay.erase(id: id == "all" ? nil : id)
        return ToolResult(ok: true)
    }
}
