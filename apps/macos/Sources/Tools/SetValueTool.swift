import ApplicationServices
import Carbon
import Foundation
import Shared

/// `ui.set_value`: set a field's value through `AXUIElementSetAttributeValue`.
///
/// Some editors expose a text area whose value can't be set through
/// Accessibility. Then, and only then, it focuses the element, selects its
/// contents and types the text, which has the same result
/// (docs/behaviour.md › Control modes: fall back to typing only when it must).
@MainActor
public final class SetValueTool: ToolHandling {
    public let name = "ui.set_value"
    public typealias SetValue = @MainActor (AXElementBox, String) async -> AXError
    public typealias Focus = @MainActor (AXElementBox) async -> AXError

    private let permissions: any ToolPermissions
    private let store: ElementStore
    private let driver: InputDriver?
    private let secureInput: @MainActor () -> Bool
    private let setValue: SetValue
    private let focus: Focus

    public init(
        permissions: any ToolPermissions,
        store: ElementStore,
        driver: InputDriver? = nil,
        secureInput: @escaping @MainActor () -> Bool = { IsSecureEventInputEnabled() },
        setValue: SetValue? = nil,
        focus: Focus? = nil
    ) {
        self.permissions = permissions
        self.store = store
        self.driver = driver
        self.secureInput = secureInput
        self.setValue = setValue ?? { box, text in await AXBridge.setValue(box, text: text) }
        self.focus = focus ?? { box in await AXBridge.setFocused(box) }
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
        let error = await setValue(box, text)
        if error == .success || error == .apiDisabled {
            return .fromAccessibility(error)
        }
        if case .element(let reference) = target {
            await AXTarget.activate(reference: reference, in: store)
        }
        return await typeInstead(text, into: box, after: error)
    }

    private func typeInstead(_ text: String, into box: AXElementBox, after error: AXError) async -> ToolResult {
        guard let driver else { return .fromAccessibility(error) }
        guard await focus(box) == .success else { return .fromAccessibility(error) }
        if secureInput() {
            return .failure(.blockedByOs, message: "secure input is on")
        }
        guard let selectAll = KeyCombo(parsing: "cmd+a"),
              driver.keys(selectAll),
              driver.type(text)
        else {
            return .failure(.badMessage, message: "could not synthesize typing")
        }
        return ToolResult(ok: true)
    }
}
