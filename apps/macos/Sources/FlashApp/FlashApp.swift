import AppKit
import CoreBridge
import Onboarding
import Settings
import Shared
import Tools
import SwiftUI
import Updates

@main
@MainActor
struct FlashApp: App {
    @State private var coordinator = AppCoordinator()

    init() {
        Updater.shared.start()
        ScreenStreamKeeper.shared.start()
    }

    var body: some Scene {
        MenuBarExtra {
            Text("Flash \(coordinator.coreVersion)")
                .accessibilityLabel("Flash version \(coordinator.coreVersion)")
            Divider()
            Button("Start Session") {
                coordinator.startSession()
            }
            .disabled(coordinator.isSessionOpen)
            // The shortcut needs two hands on the keys; the menu bar gives
            // keyboard and voice-only users Start, Mute and Stop.
            Button(coordinator.isMuted ? "Unmute Microphone" : "Mute Microphone") {
                coordinator.toggleMute()
            }
            .disabled(!coordinator.isSessionOpen)
            Button("Stop Session") {
                coordinator.stopSession(.menu)
            }
            .disabled(!coordinator.isSessionOpen)
            Button(coordinator.isTypingToFlash ? "Stop Typing to Flash" : "Type to Flash") {
                if coordinator.isTypingToFlash {
                    coordinator.stopTypedInput()
                } else {
                    coordinator.beginTypedInput()
                }
            }
            .disabled(!coordinator.isSessionOpen)
            Divider()
            SettingsMenuButton()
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
            .background(SettingsWindowAccessor())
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
