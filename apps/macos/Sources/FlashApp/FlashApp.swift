import AppKit
import CoreBridge
import Onboarding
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
            SettingsView(coreVersion: coordinator.coreVersion) {
                coordinator.configChanged()
            }
        }

        OnboardingScene(
            permissionsStep: { PermissionsPanel() },
            brainStep: {
                BrainSetupPanel {
                    coordinator.configChanged()
                }
            }
        )
    }
}
