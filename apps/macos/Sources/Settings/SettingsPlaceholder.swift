import SwiftUI
import Shared
import Design

/// Stands in until P1.6 replaces it with the Settings window's view. Reads the
/// real keys and Keychain so the config it sends is already honest.
@MainActor
public final class PlaceholderBrainSettings: BrainSettingsProviding {
    public init() {}

    public func currentBrain() -> BrainConfigMessage? {
        let kind = SettingsKeys.defaultBrainKind.read()
        let model = SettingsKeys.fastModel.read()
        guard !model.isEmpty else { return nil }
        let baseURL = SettingsKeys.baseURL.read()
        let key = try? Keychain.read(for: kind.rawValue)
        return BrainConfigMessage(
            kind: kind,
            model: model,
            baseURL: baseURL.isEmpty ? nil : baseURL,
            apiKey: key
        )
    }

    public func currentSettings() -> JSONObject {
        [
            "control_mode": .string(SettingsKeys.controlMode.read().rawValue),
            "blocked_apps": .array(SettingsKeys.blockedApps.read().map { .string($0) }),
            "session_timeout": .number(Double(SettingsKeys.sessionTimeout.read())),
            "answer_with": .string(SettingsKeys.answerWith.read().rawValue),
            "speak_answers": .bool(SettingsKeys.speakAnswers.read()),
            "interrupting": .bool(SettingsKeys.interrupting.read()),
            "history_enabled": .bool(SettingsKeys.historyEnabled.read()),
        ]
    }
}

/// Placeholder content for the Settings scene until P1.6.
public struct PlaceholderSettingsView: View {
    public init() {}

    public var body: some View {
        Form {
            Section("General") {
                LabeledContent("Settings", value: "Coming with P1.6")
            }
        }
        .formStyle(.grouped)
        .padding(Tokens.Spacing.l)
    }
}
