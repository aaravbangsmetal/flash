import CoreGraphics
import Foundation
import Shared

/// `ui.move`: move the real pointer to a target without clicking.
@MainActor
public final class MoveTool: ToolHandling {
    public let name = "ui.move"
    private let permissions: any ToolPermissions
    private let store: ElementStore
    private let driver: InputDriver

    public init(permissions: any ToolPermissions, store: ElementStore, driver: InputDriver) {
        self.permissions = permissions
        self.store = store
        self.driver = driver
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard permissions.hasAccessibility else {
            return .permissionMissing("accessibility")
        }
        guard let target = TargetParser.parse(args["target"]) else {
            return .badArguments("target must be \"#N\" or {x, y}")
        }
        guard let point = await AXTarget.center(of: target, in: store) else {
            return .badArguments("target not found")
        }
        if case .element(let reference) = target {
            await AXTarget.activate(reference: reference, in: store)
        }
        guard driver.move(to: point) else {
            return .failure(.badMessage, message: "could not move the pointer")
        }
        return ToolResult(ok: true)
    }
}
