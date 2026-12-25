import Carbon
import Foundation
import Shared

/// `ui.keys`: press a key combination such as "cmd+shift+t" through CGEvent.
@MainActor
public final class KeysTool: ToolHandling {
    public let name = "ui.keys"
    private let permissions: any ToolPermissions
    private let driver: InputDriver
    private let secureInput: @MainActor () -> Bool

    public init(
        permissions: any ToolPermissions,
        driver: InputDriver,
        secureInput: @escaping @MainActor () -> Bool = { IsSecureEventInputEnabled() }
    ) {
        self.permissions = permissions
        self.driver = driver
        self.secureInput = secureInput
    }

    public func run(args: JSONObject) async -> ToolResult {
        guard permissions.hasAccessibility else {
            return .permissionMissing("accessibility")
        }
        guard let raw = args["combo"]?.stringValue else {
            return .badArguments("combo must be a string")
        }
        guard let combo = KeyCombo(parsing: raw) else {
            return .badArguments("combo must be modifiers plus one key, e.g. cmd+shift+t")
        }
        if secureInput() {
            return .failure(.blockedByOs, message: "secure input is on")
        }
        guard driver.keys(combo) else {
            return .failure(.badMessage, message: "could not synthesize keys")
        }
        return ToolResult(ok: true)
    }
}
