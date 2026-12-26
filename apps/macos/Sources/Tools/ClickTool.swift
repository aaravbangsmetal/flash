import CoreGraphics
import Foundation
import Shared

/// `ui.click`: click with the real pointer. For a single left click on a
/// referenced element it presses through Accessibility first and only falls
/// back to synthetic input; the user's pointer is put back afterwards.
@MainActor
public final class ClickTool: ToolHandling {
    public let name = "ui.click"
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
        let button: PointerButton
        if let raw = args["button"] {
            guard let text = raw.stringValue, let parsed = PointerButton(rawValue: text) else {
                return .badArguments("button must be left, right or middle")
            }
            button = parsed
        } else {
            button = .left
        }
        let count: Int
        if let raw = args["count"] {
            guard let value = raw.intValue,
                  value >= 1,
                  value <= ToolLimits.maxClickCount
            else {
                return .badArguments("count must be between 1 and \(ToolLimits.maxClickCount)")
            }
            count = value
        } else {
            count = 1
        }

        switch target {
        case .element(let reference):
            guard let box = store.box(for: reference) else {
                return .badArguments("target not found")
            }
            if button == .left, count == 1 {
                let error = await AXBridge.press(box)
                if error == .success { return ToolResult(ok: true) }
                if error == .apiDisabled { return .permissionMissing("accessibility") }
            }
            guard let center = await AXBridge.center(of: box) else {
                return .badArguments("target has no frame")
            }
            await AXTarget.activate(reference: reference, in: store)
            guard driver.click(at: center, button: button, count: count) else {
                return .failure(.badMessage, message: "could not synthesize click")
            }
            return ToolResult(ok: true)
        case .point(let point):
            guard driver.click(at: point, button: button, count: count) else {
                return .failure(.badMessage, message: "could not synthesize click")
            }
            return ToolResult(ok: true)
        }
    }
}
