import Carbon
import Foundation
import Shared

/// `ui.type`: type text as keyboard input through CGEvent.
@MainActor
public final class TypeTool: ToolHandling {
    public let name = "ui.type"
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
        guard let text = args["text"]?.stringValue else {
            return .badArguments("text must be a string")
        }
        if secureInput() {
            return .failure(.blockedByOs, message: "secure input is on")
        }
        guard driver.type(text) else {
            return .failure(.badMessage, message: "could not synthesize typing")
        }
        return ToolResult(ok: true)
    }
}
