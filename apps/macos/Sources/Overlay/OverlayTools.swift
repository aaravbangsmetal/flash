import CoreGraphics
import Foundation
import Shared

/// Parses protocol tool arguments into the overlay's types. Raw colour values
/// are normalised away here as well as in the presenter.
public enum OverlayArguments {
    public static func target(_ value: JSONValue?) -> ScreenTarget? {
        guard let value else { return nil }
        if let reference = value.stringValue {
            // Element references are `#N`, the shape `screen.read` emits.
            guard reference.hasPrefix("#"),
                  reference.count > 1,
                  reference.dropFirst().allSatisfy(\.isNumber) else {
                return nil
            }
            return .element(reference)
        }
        guard let object = value.objectValue,
              let x = object["x"]?.doubleValue,
              let y = object["y"]?.doubleValue,
              x.isFinite,
              y.isFinite else {
            return nil
        }
        return .point(CGPoint(x: x, y: y))
    }

    public static func style(_ value: JSONValue?) -> DrawStyle? {
        guard let object = value?.objectValue else { return nil }
        let size = object["size"]?.stringValue
            .flatMap(TextSize.init(rawValue:)) ?? .medium
        let color = object["color"]?.stringValue ?? SystemColorName.accent.rawValue
        return DrawStyle(size: size, color: color).normalized
    }
}

/// `cursor.point`: glide Flash's cursor to a target without acting.
@MainActor
public final class CursorPointTool: ToolHandling {
    public let name = "cursor.point"
    private let overlay: any OverlayPresenting

    public init(overlay: any OverlayPresenting) {
        self.overlay = overlay
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard let target = OverlayArguments.target(args["target"]) else {
            return ToolResult(ok: false, error: ErrorCode.badMessage.rawValue)
        }
        overlay.point(at: target, label: args["label"]?.stringValue)
        return ToolResult(ok: true)
    }
}

/// `draw.mark`: add an arrow, circle, box, highlight or text mark.
@MainActor
public final class DrawMarkTool: ToolHandling {
    public let name = "draw.mark"
    private let overlay: any OverlayPresenting

    public init(overlay: any OverlayPresenting) {
        self.overlay = overlay
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard let id = args["id"]?.stringValue, !id.isEmpty,
              let kindRaw = args["kind"]?.stringValue,
              let kind = DrawKind(rawValue: kindRaw),
              let at = OverlayArguments.target(args["at"]) else {
            return ToolResult(ok: false, error: ErrorCode.badMessage.rawValue)
        }
        var to: ScreenTarget?
        if let rawTo = args["to"], rawTo != .null {
            guard let parsed = OverlayArguments.target(rawTo) else {
                return ToolResult(ok: false, error: ErrorCode.badMessage.rawValue)
            }
            to = parsed
        }
        let mark = DrawMark(
            id: id,
            kind: kind,
            at: at,
            to: to,
            text: args["text"]?.stringValue,
            style: OverlayArguments.style(args["style"])
        )
        overlay.mark(mark)
        return ToolResult(ok: true)
    }
}

/// `draw.edit`: restyle or move an existing mark.
@MainActor
public final class DrawEditTool: ToolHandling {
    public let name = "draw.edit"
    private let overlay: any OverlayPresenting

    public init(overlay: any OverlayPresenting) {
        self.overlay = overlay
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard let id = args["id"]?.stringValue, !id.isEmpty else {
            return ToolResult(ok: false, error: ErrorCode.badMessage.rawValue)
        }
        var at: ScreenTarget?
        if let rawAt = args["at"], rawAt != .null {
            guard let parsed = OverlayArguments.target(rawAt) else {
                return ToolResult(ok: false, error: ErrorCode.badMessage.rawValue)
            }
            at = parsed
        }
        overlay.edit(id: id, style: OverlayArguments.style(args["style"]), at: at)
        return ToolResult(ok: true)
    }
}

/// `draw.erase`: erase one mark, or every mark when the id is `"all"`.
@MainActor
public final class DrawEraseTool: ToolHandling {
    public let name = "draw.erase"
    private let overlay: any OverlayPresenting

    public init(overlay: any OverlayPresenting) {
        self.overlay = overlay
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard let id = args["id"]?.stringValue, !id.isEmpty else {
            return ToolResult(ok: false, error: ErrorCode.badMessage.rawValue)
        }
        overlay.erase(id: id == "all" ? nil : id)
        return ToolResult(ok: true)
    }
}

@MainActor
public enum OverlayTools {
    /// Registers the four overlay tools, replacing the placeholders.
    public static func register(
        in registry: ToolRegistry,
        overlay: any OverlayPresenting
    ) {
        registry.register(CursorPointTool(overlay: overlay))
        registry.register(DrawMarkTool(overlay: overlay))
        registry.register(DrawEditTool(overlay: overlay))
        registry.register(DrawEraseTool(overlay: overlay))
    }
}
