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
        MenuBarExtra {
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
                coordinator.stopSession(.quit)
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        } label: {
            Image(systemName: "sparkles")
                .background(SettingsOpener(coordinator: coordinator))
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView(
                coreVersion: coordinator.coreVersion,
                sectionRequest: coordinator.settingsRequest?.section,
                sectionRequestGeneration: coordinator.settingsRequest?.generation ?? 0
            ) {
                coordinator.configChanged()
            }
        }

        OnboardingScene(
            permissionsStep: { PermissionsPanel() },
            brainStep: {
                BrainSetupPanel {
                    coordinator.configChanged()
                }
            },
            onRevealNotch: {
                coordinator.revealNotch()
            }
        )
    }
}
