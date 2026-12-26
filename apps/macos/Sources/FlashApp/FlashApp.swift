import AppKit
import CoreBridge
import Onboarding
import Settings
import Shared
import SwiftUI
import Updates

@main
@MainActor
struct FlashApp: App {
    @State private var coordinator = AppCoordinator()

    init() {
        Updater.shared.start()
    }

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
            // The product's name as plain text: no glyph or mark, still a
            // visible, clickable item that VoiceOver reads as "Flash".
            Text("Flash")
                .background(SettingsOpener(coordinator: coordinator))
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView(
                coreVersion: coordinator.coreVersion,
                sectionRequest: coordinator.settingsRequest?.section,
                sectionRequestGeneration: coordinator.settingsRequest?.generation ?? 0,
                brainProbe: CoreBrainModelProbe()
            ) {
                coordinator.configChanged()
            }
        }

        OnboardingScene(
            permissionsStep: { PermissionsPanel() },
            brainStep: {
                BrainSetupPanel(probe: CoreBrainModelProbe()) {
                    coordinator.configChanged()
                }
            },
            onRevealNotch: {
                coordinator.revealNotch()
            }
        )
    }
}
