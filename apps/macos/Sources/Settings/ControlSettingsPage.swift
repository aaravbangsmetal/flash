import AppKit
import Design
import Shared
import SwiftUI
import UniformTypeIdentifiers

/// Control: background or takeover, and apps Flash must never touch.
@MainActor
public struct ControlSettingsPage: View {
    private let model: SettingsModel

    public init(model: SettingsModel) {
        self.model = model
    }

    public var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Control mode", selection: $model.controlMode) {
                    Text("Background").tag(ControlMode.background)
                    Text("Takeover").tag(ControlMode.takeover)
                }
                Text(controlExplanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("How Flash acts")
            }

            Section {
                if model.blockedApps.isEmpty {
                    Text("No blocked apps.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.blockedApps, id: \.self) { app in
                        HStack(spacing: Tokens.Spacing.s) {
                            Text(BlockedApps.displayName(for: app))
                            Spacer(minLength: Tokens.Spacing.s)
                            Button(
                                SettingsAccessibility.removeBlockedAppLabel(
                                    BlockedApps.displayName(for: app)
                                ),
                                systemImage: "minus.circle"
                            ) {
                                model.removeBlockedApp(app)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        }
                    }
                }
                Button("Add App…", systemImage: "plus") {
                    chooseApps()
                }
                .accessibilityHint(SettingsAccessibility.addBlockedAppHint)
            } header: {
                Text("Apps Flash must never touch")
            } footer: {
                Text("Flash still always asks before sending messages, deleting files, buying, using passwords or passkeys, quitting an app with unsaved changes, or running a shell command.")
            }
        }
        .formStyle(.grouped)
    }

    private var controlExplanation: String {
        switch model.controlMode {
        case .background:
            "Flash presses buttons and sets text through Accessibility. It clicks or types only when it must, puts your pointer back afterwards, and leaves the mouse yours."
        case .takeover:
            "Flash moves the real pointer for drawing, dragging, canvas apps and games. Moving the mouse or pressing a key stops the run."
        }
    }

    private func chooseApps() {
        let model = model
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Block"
        panel.message = "Choose apps Flash must never touch."
        if let apps = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first {
            panel.directoryURL = apps
        }
        panel.begin { response in
            guard response == .OK else { return }
            let identifiers = panel.urls.map { url in
                if let bundleID = Bundle(url: url)?.bundleIdentifier, !bundleID.isEmpty {
                    return bundleID
                }
                return url.deletingPathExtension().lastPathComponent
            }
            Task { @MainActor in
                model.addBlockedApps(identifiers)
            }
        }
    }
}
