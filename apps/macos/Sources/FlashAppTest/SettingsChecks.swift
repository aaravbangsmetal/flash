import Foundation
import Settings
import SwiftUI

/// P1.6 adds Settings checks here. F0 registers the placeholder surface so
/// `--render` proves the offscreen capture pipeline from the start.
@MainActor
enum SettingsChecks {
    static func register(in registry: CheckRegistry) {
        registry.addSurface("settings-placeholder") {
            AnyView(PlaceholderSettingsView())
        }
    }
}
