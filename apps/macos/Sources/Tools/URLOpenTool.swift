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
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            // Prefer a browser that is already open and can handle the link,
            // so asking for a site uses the browser the user is in instead of
            // launching the default one in a second window.
            let handlers = NSWorkspace.shared.urlsForApplications(toOpen: url)
                .map { $0.standardizedFileURL }
            let running = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && !$0.isTerminated
            }
            func handles(_ app: NSRunningApplication) -> Bool {
                guard let bundle = app.bundleURL?.standardizedFileURL else { return false }
                return handlers.contains(bundle)
            }
            let front = NSWorkspace.shared.frontmostApplication
            let target = [front].compactMap { $0 }.first(where: handles)
                ?? running.first(where: handles)
            if let target, let bundle = target.bundleURL {
                _ = try await NSWorkspace.shared.open(
                    [url],
                    withApplicationAt: bundle,
                    configuration: configuration
                )
            } else {
                _ = try await NSWorkspace.shared.open(url, configuration: configuration)
            }
            return ToolResult(ok: true)
        } catch {
            return .failure(.badMessage, message: "could not open url")
        }
    }
}
