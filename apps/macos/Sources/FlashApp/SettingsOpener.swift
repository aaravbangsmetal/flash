import AppKit
import Settings
import SwiftUI

/// Shows Settings and brings the menu-bar app forward. A menu-bar-only app is
/// not active by default, so opening the window alone leaves it behind the
/// user's current app.
@MainActor
private func presentSettings(_ open: @escaping @MainActor () -> Void) {
    let app = NSApplication.shared
    let wasAccessory = app.activationPolicy() != .regular
    // A menu-bar-only app cannot become the active app with a key window.
    // Temporarily act as a regular app while showing Settings, then return to
    // the menu-bar-only policy once the window is up.
    if wasAccessory {
        _ = app.setActivationPolicy(.regular)
    }
    app.activate()
    open()
    Task { @MainActor in
        // SwiftUI creates or orders the Settings window asynchronously.
        try? await Task.sleep(for: .milliseconds(200))
        for window in app.windows
        where window.identifier?.rawValue == SettingsWindowAccessor.identifier {
            window.orderFrontRegardless()
            window.makeKey()
        }
        if wasAccessory {
            _ = app.setActivationPolicy(.accessory)
        }
        app.activate()
    }
}

/// Tags SwiftUI's Settings window so `presentSettings` can raise it over the
/// app that was in front when the menu item was clicked.
@MainActor
struct SettingsWindowAccessor: NSViewRepresentable {
    static let identifier = "flash.settings"

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { view.window?.identifier = NSUserInterfaceItemIdentifier(Self.identifier) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { nsView.window?.identifier = NSUserInterfaceItemIdentifier(Self.identifier) }
    }
}

/// The Settings… menu item. Unlike `SettingsLink`, it activates Flash first so
/// the window comes to the front instead of opening behind the current app.
@MainActor
struct SettingsMenuButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings…") {
            presentSettings { openSettings() }
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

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
                presentSettings { openSettings() }
            }
    }
}
