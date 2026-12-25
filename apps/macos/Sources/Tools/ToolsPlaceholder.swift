import Foundation
import Shared

/// Compatibility shim: AppCoordinator still calls this placeholder entry point.
/// P1.4 replaces the old placeholder handler with the real tool catalog.
public enum PlaceholderToolHandler {
    @MainActor
    public static func registerAll(in registry: ToolRegistry) {
        FlashTools.registerAll(in: registry)
    }
}
