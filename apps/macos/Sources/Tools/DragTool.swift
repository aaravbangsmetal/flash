import Foundation
import Shared

/// `ui.drag`: drag the real pointer from one target to another. The protocol
/// allows it in takeover mode only; the pointer stays at the destination.
@MainActor
public final class DragTool: ToolHandling {
    public let name = "ui.drag"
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
        guard let fromTarget = TargetParser.parse(args["from"]) else {
            return .badArguments("from must be \"#N\" or {x, y}")
        }
        guard let toTarget = TargetParser.parse(args["to"]) else {
            return .badArguments("to must be \"#N\" or {x, y}")
        }
        guard let from = await AXTarget.center(of: fromTarget, in: store) else {
            return .badArguments("from target not found")
        }
        guard let to = await AXTarget.center(of: toTarget, in: store) else {
            return .badArguments("to target not found")
        }
        if case .element(let reference) = fromTarget {
            await AXTarget.activate(reference: reference, in: store)
        }
        guard driver.drag(from: from, to: to) else {
            return .failure(.badMessage, message: "could not synthesize drag")
        }
        return ToolResult(ok: true)
    }
}
