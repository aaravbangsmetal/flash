import AppKit
import Foundation
import Shared

/// `url.open`: open an absolute URL in the user's default handler.
@MainActor
public final class URLOpenTool: ToolHandling {
    public let name = "url.open"

    public init() {}

    public func run(args: JSONObject) async -> ToolResult {
        guard let raw = args["url"]?.stringValue else {
            return .badArguments("url must be a string")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host(),
              !host.isEmpty
        else {
            return .badArguments("url must be an http or https link")
        }
        do {
            _ = try await NSWorkspace.shared.open(
                url,
                configuration: NSWorkspace.OpenConfiguration()
            )
            return ToolResult(ok: true)
        } catch {
            return .failure(.badMessage, message: "could not open url")
        }
    }
}
