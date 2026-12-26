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
    private let driver: InputDriver?

    public init(permissions: any ToolPermissions, store: ElementStore, driver: InputDriver? = nil) {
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
        guard let box = await AXTarget.resolve(target, in: store) else {
            return .badArguments("target not found")
        }
        let error = await AXBridge.press(box)
        if error == .success { return ToolResult(ok: true) }
        if error == .apiDisabled { return .permissionMissing("accessibility") }
        // Some controls expose no press action. A click at the element's
        // centre is the fallback, after bringing its app to the front.
        if let driver, let center = await AXBridge.center(of: box) {
            if case .element(let reference) = target {
                await AXTarget.activate(reference: reference, in: store)
            }
            if driver.click(at: center, button: .left, count: 1) {
                return ToolResult(ok: true)
            }
        }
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
