import Foundation
import Shared

/// `ui.set_value`: set a field's value through `AXUIElementSetAttributeValue`.
@MainActor
public final class SetValueTool: ToolHandling {
    public let name = "ui.set_value"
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
        guard let text = args["text"]?.stringValue else {
            return .badArguments("text must be a string")
        }
        guard let box = await AXTarget.resolve(target, in: store) else {
            return .badArguments("target not found")
        }
        let error = await AXBridge.setValue(box, text: text)
        return .fromAccessibility(error)
    }
}
