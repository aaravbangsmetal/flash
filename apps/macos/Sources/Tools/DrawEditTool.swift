import Foundation
import Shared

/// `draw.edit`: restyle, move or pin an existing mark or on-screen card.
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
        var color: String?
        if let raw = args["color"], raw != .null {
            guard let text = raw.stringValue else {
                return .badArguments("color must be a system colour name")
            }
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard DrawStyleParser.systemColorNames.contains(normalized) else {
                return .badArguments("color must be a system colour name")
            }
            color = normalized
        }
        var move: OverlayMove?
        if let raw = args["move"], raw != .null {
            guard let text = raw.stringValue, let parsed = OverlayMove(rawValue: text.lowercased()) else {
                return .badArguments("move must be left, right, up, down or pointer")
            }
            move = parsed
        }
        var sizeStep: Int?
        if let raw = args["sizeStep"], raw != .null {
            guard let value = raw.intValue, value == 1 || value == -1 else {
                return .badArguments("sizeStep must be 1 or -1")
            }
            sizeStep = value
        }
        var pinned: Bool?
        if let raw = args["pinned"], raw != .null {
            guard let value = raw.boolValue else {
                return .badArguments("pinned must be a boolean")
            }
            pinned = value
        }
        guard let overlay else {
            return .failure(.badMessage, message: "overlay is not available")
        }
        if color != nil || move != nil || sizeStep != nil || pinned != nil || id == "that" || id == "it" {
            overlay.edit(
                OverlayEdit(
                    id: id,
                    style: style,
                    color: color,
                    at: at,
                    move: move,
                    sizeStep: sizeStep,
                    pinned: pinned
                )
            )
        } else {
            overlay.edit(id: id, style: style, at: at)
        }
        return ToolResult(ok: true)
    }
}
