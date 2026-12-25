import Foundation
import Shared

/// Stands in until P1.4 replaces each handler with a real implementation.
/// Every protocol tool is registered so the core's calls get an honest
/// answer instead of hanging.
@MainActor
public final class PlaceholderToolHandler: ToolHandling {
    public let name: String

    public init(name: String) {
        self.name = name
    }

    public func run(args: JSONObject) async -> ToolResult {
        ToolResult(ok: false, error: "not_implemented")
    }

    /// Registers one placeholder per protocol tool, in protocol order.
    public static func registerAll(in registry: ToolRegistry) {
        for name in ProtocolTool.all {
            registry.register(PlaceholderToolHandler(name: name))
        }
    }
}
