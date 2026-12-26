import Foundation
import Shared

/// `ui.focus`: give an element keyboard focus through Accessibility.
@MainActor
public final class FocusTool: ToolHandling {
    public let name = "ui.focus"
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
        if case .element(let reference) = target {
            await AXTarget.activate(reference: reference, in: store)
        }
        let error = await AXBridge.setFocused(box)
        return .fromAccessibility(error)
    }
}
