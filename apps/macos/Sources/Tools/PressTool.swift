import ApplicationServices
import Foundation
import Shared

/// `ui.press`: press a target through the Accessibility action, never by
/// clicking a guess.
@MainActor
public final class PressTool: ToolHandling {
    public let name = "ui.press"
    private let permissions: any ToolPermissions
    private let store: ElementStore

    public init(permissions: any ToolPermissions, store: ElementStore) {
        self.permissions = permissions
        self.store = store
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard permissions.hasAccessibility else {
            return .permissionMissing("accessibility")
        }
        guard let target = TargetParser.parse(args["target"]) else {
            return .badArguments("target must be \"#N\" or {x, y}")
        }
        guard let box = await AXTarget.resolve(target, in: store) else {
            return .badArguments("target not found")
        }
        let error = await AXBridge.press(box)
        return .fromAccessibility(error)
    }
}

extension ToolResult {
    static func fromAccessibility(_ error: AXError) -> ToolResult {
        if error == .success { return ToolResult(ok: true) }
        if error == .apiDisabled { return .permissionMissing("accessibility") }
        return .failure(.badMessage, message: "accessibility action failed")
    }
}
