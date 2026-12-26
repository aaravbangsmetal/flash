import Accessibility
import Design
import Shared
import SwiftUI

/// Privacy: what is sent, whether history is kept, and clearing it.
@MainActor
public struct PrivacySettingsPage: View {
    private let model: SettingsModel
    private let history: any HistoryClearing
    @State private var confirmingClear = false
    @State private var cleared = false
    @Environment(\.colorSchemeContrast) private var contrast

    public init(model: SettingsModel, history: any HistoryClearing) {
        self.model = model
        self.history = history
    }

    public var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Text("Your words and, when a request needs it, the screen as text go to the model provider you chose. A screenshot goes only when the text isn't enough.")
                Text("Speech to text runs on this Mac with Apple's on-device speech.")
                Text("API keys live in your Keychain and are sent only to their provider.")
            } header: {
                Text("What gets sent")
            } footer: {
                Text("Flash never logs what's on screen, what you say or type, model replies, or keys.")
            }

            Section {
                Toggle("Keep a history on this Mac", isOn: $model.historyEnabled)
                Button("Clear History…", role: .destructive) {
                    confirmingClear = true
                }
                .accessibilityHint(SettingsAccessibility.clearHistoryHint)
                if cleared {
                    Label(
                        SettingsAccessibility.historyCleared,
                        systemImage: "checkmark.circle.fill"
                    )
                    .foregroundStyle(contrast == .increased ? Color.primary : Color.green)
                    .font(.callout)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(SettingsAccessibility.historyCleared)
                }
            } header: {
                Text("History")
            } footer: {
                Text("History is kept on this Mac only. Turning it off stops new sessions from being kept.")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            "Clear history?",
            isPresented: $confirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) {
                history.clear()
                cleared = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes Flash's saved history from this Mac. It can't be undone.")
        }
        .onChange(of: model.historyEnabled) { _, enabled in
            if !enabled {
                cleared = false
            }
        }
        .onChange(of: cleared) { _, isCleared in
            if isCleared {
                AccessibilityNotification.Announcement(
                    SettingsAccessibility.historyCleared
                ).post()
            }
        }
    }
}
