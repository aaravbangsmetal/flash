import CoreGraphics
import Foundation
import Shared

/// `ui.scroll`: scroll at a target or at the pointer's window, putting the
/// pointer back when it had to move.
@MainActor
public final class ScrollTool: ToolHandling {
    public let name = "ui.scroll"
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
        guard let dx = args["dx"]?.doubleValue, dx.isFinite else {
            return .badArguments("dx must be a number")
        }
        guard let dy = args["dy"]?.doubleValue, dy.isFinite else {
            return .badArguments("dy must be a number")
        }
        var point: CGPoint?
        if args["target"] != nil {
            guard let target = TargetParser.parse(args["target"]) else {
                return .badArguments("target must be \"#N\" or {x, y}")
            }
            guard let center = await AXTarget.center(of: target, in: store) else {
                return .badArguments("target not found")
            }
            if case .element(let reference) = target {
                await AXTarget.activate(reference: reference, in: store)
            }
            point = center
        }
        guard driver.scroll(at: point, dx: dx, dy: dy) else {
            return .failure(.badMessage, message: "could not synthesize scroll")
        }
        return ToolResult(ok: true)
    }
}
