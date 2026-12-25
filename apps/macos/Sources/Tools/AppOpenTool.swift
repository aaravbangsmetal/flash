import AppKit
import Foundation
import Shared

/// `app.open`: open an app by name or bundle identifier through NSWorkspace.
@MainActor
public final class AppOpenTool: ToolHandling {
    public let name = "app.open"

    public init() {}

    public func run(args: JSONObject) async -> ToolResult {
        let name = args["name"]?.stringValue
        let bundleID = args["bundle_id"]?.stringValue
        if args["name"] != nil, name == nil {
            return .badArguments("name must be a string")
        }
        if args["bundle_id"] != nil, bundleID == nil {
            return .badArguments("bundle_id must be a string")
        }
        guard (name != nil) != (bundleID != nil) else {
            return .badArguments("give exactly one of name or bundle_id")
        }
        let url: URL?
        if let bundleID {
            url = AppLocator.url(forBundleID: bundleID)
        } else if let name {
            url = await AppLocator.url(forName: name)
        } else {
            url = nil
        }
        guard let url else {
            return .badArguments("app not found")
        }
        do {
            _ = try await NSWorkspace.shared.openApplication(
                at: url,
                configuration: NSWorkspace.OpenConfiguration()
            )
            return ToolResult(ok: true)
        } catch {
            return .failure(.badMessage, message: "could not open app")
        }
    }
}
