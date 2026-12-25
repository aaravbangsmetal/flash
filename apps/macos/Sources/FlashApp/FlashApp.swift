import AppKit
import CoreBridge
import Settings
import Shared
import SwiftUI

@main
@MainActor
struct FlashApp: App {
    @State private var coordinator = AppCoordinator()

    var body: some Scene {
        MenuBarExtra("Flash", systemImage: "sparkles") {
            Text("Flash \(coordinator.coreVersion)")
            Divider()
            Button("Start Session") {
                coordinator.startSession()
            }
            SettingsLink {
                Text("Settings…")
            }
            Divider()
            Button("Quit Flash") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .menuBarExtraStyle(.menu)

        Settings {
            PlaceholderSettingsView()
        }
    }
}
