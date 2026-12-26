import AppKit
import Settings
import SwiftUI

/// Shows Settings and brings the menu-bar app forward. A menu-bar-only app is
/// not active by default, so opening the window alone leaves it behind the
/// user's current app.
@MainActor
private func presentSettings(_ open: @escaping @MainActor () -> Void) {
    let app = NSApplication.shared
    if app.activationPolicy() != .regular {
        _ = app.setActivationPolicy(.regular)
    }
    app.activate()
    open()
    Task { @MainActor in
        // SwiftUI creates or orders the Settings window asynchronously.
        try? await Task.sleep(for: .milliseconds(150))
        app.activate()
        for window in app.windows
        where window.identifier?.rawValue == SettingsWindowAccessor.identifier {
            window.orderFrontRegardless()
            window.makeKey()
        }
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

/// Tags SwiftUI's Settings window so `presentSettings` can raise it over the
/// app that was in front when the menu item was clicked. While Settings is
/// open the app acts as a regular app so its window can be key and front; it
/// returns to the menu-bar-only policy when the window closes.
@MainActor
struct SettingsWindowAccessor: NSViewRepresentable {
    static let identifier = "flash.settings"

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.identifier = NSUserInterfaceItemIdentifier(SettingsWindowAccessor.identifier)
            if NSApplication.shared.activationPolicy() != .regular {
                _ = NSApplication.shared.setActivationPolicy(.regular)
            }
            NSApplication.shared.activate()
            window.makeKeyAndOrderFront(nil)
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    _ = NSApplication.shared.setActivationPolicy(.accessory)
                }
            }
        }
    }

    func makeNSView(context: Context) -> NSView {
        Probe()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
