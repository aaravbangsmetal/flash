import Settings
import SwiftUI

/// Opens Settings when the coordinator asks for a section, such as Brains after
/// the core reports that no model is set up. It lives on the always-mounted
/// menu bar label, where SwiftUI's `openSettings` environment action is available.
@MainActor
struct SettingsOpener: View {
    let coordinator: AppCoordinator
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: coordinator.settingsRequest) { _, request in
                guard request != nil else { return }
                openSettings()
            }
    }
}
