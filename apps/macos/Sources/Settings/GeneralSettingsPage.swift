import Accessibility
import Design
import Shared
import SwiftUI

/// General: start key, launch at login and session timeout.
@MainActor
public struct GeneralSettingsPage: View {
    private let model: SettingsModel
    private let launch: any LaunchAtLoginControlling
    @State private var launchAtLogin: Bool
    @State private var launchError: String?
    @Environment(\.colorSchemeContrast) private var contrast

    public init(model: SettingsModel, launch: any LaunchAtLoginControlling) {
        self.model = model
        self.launch = launch
        _launchAtLogin = State(initialValue: launch.isEnabled)
    }

    public var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Start key", selection: $model.startKey) {
                    Text("Control–Option (⌃⌥)")
                        .tag(StartKey.controlOption)
                        .accessibilityLabel(SettingsAccessibility.startKeyOption)
                }
            } header: {
                Text("Session")
            } footer: {
                Text("Tap both keys together and let go to start a session, or to mute and unmute the mic during one.")
            }

            Section {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            try launch.setEnabled(enabled)
                            model.launchAtLogin = enabled
                            launchError = nil
                        } catch {
                            launchAtLogin = launch.isEnabled
                            launchError = "macOS couldn't change the login item. Try again in System Settings › General › Login Items."
                        }
                    }
                if let launchError {
                    Text(launchError)
                        .font(.footnote)
                        .foregroundStyle(contrast == .increased ? Color.primary : Color.red)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(launchError)
                }
            } header: {
                Text("Launch")
            } footer: {
                Text("Open Flash when you log in.")
            }

            Section {
                Toggle("End idle sessions", isOn: $model.sessionTimeoutEnabled)
                Stepper(
                    "Minutes without speech: \(model.sessionTimeoutMinutes)",
                    value: $model.sessionTimeoutMinutes,
                    in: 1...60
                )
                .disabled(!model.sessionTimeoutEnabled)
                .accessibilityLabel(SettingsAccessibility.sessionTimeoutLabel)
                .accessibilityValue(
                    SettingsAccessibility.minutesValue(model.sessionTimeoutMinutes)
                )
            } header: {
                Text("Sessions")
            } footer: {
                Text("After this long without speech the session ends, as if you pressed Esc twice. Turn it off to keep a session open until you stop it.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: launchError) { _, error in
            if let error {
                AccessibilityNotification.Announcement(
                    SettingsAccessibility.launchAtLoginFailure(error)
                ).post()
            }
        }
    }
}
