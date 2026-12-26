import Foundation
import Shared

/// Reads the current brain and behaviour settings for the core's `config`
/// message. Keys come from the Keychain and stay in memory only.
@MainActor
public final class BrainSettings: BrainSettingsProviding {
    private let defaults: UserDefaults
    private let secrets: any SecretStoring

    public init(
        defaults: UserDefaults = .standard,
        secrets: any SecretStoring = KeychainSecretStore()
    ) {
        self.defaults = defaults
        self.secrets = secrets
    }

    public func currentBrain() -> BrainConfigMessage? {
        let kind = SettingsKeys.defaultBrainKind.read(from: defaults)
        // Codex uses the user's own signed-in CLI and never takes a model
        // choice, so Settings has no model picker for it. Every other route
        // needs a provider model before it can send a turn.
        let usesCLI = kind == .codex
        let model = usesCLI ? "" : SettingsKeys.fastModel.read(from: defaults)
        guard usesCLI || !model.isEmpty else { return nil }
        // Settings only offers a base URL for OpenAI-compatible brains. The
        // stored one must never travel with another provider's key.
        let stored = SettingsKeys.baseURL.read(from: defaults).trimmingCharacters(in: .whitespacesAndNewlines)
        let baseURL = kind == .openaiCompatible && !stored.isEmpty ? stored : nil
        let key = try? secrets.read(for: kind.rawValue)
        return BrainConfigMessage(
            kind: kind,
            model: model,
            baseURL: baseURL,
            apiKey: key.flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    public func currentSettings() -> JSONObject {
        [
            "control_mode": .string(SettingsKeys.controlMode.read(from: defaults).rawValue),
            "blocked_apps": .array(
                SettingsKeys.blockedApps.read(from: defaults).map { .string($0) }
            ),
            "session_timeout": .number(Double(SettingsKeys.sessionTimeout.read(from: defaults))),
            "answer_with": .string(SettingsKeys.answerWith.read(from: defaults).rawValue),
            "speak_answers": .bool(SettingsKeys.speakAnswers.read(from: defaults)),
            "interrupting": .bool(SettingsKeys.interrupting.read(from: defaults)),
            "history_enabled": .bool(SettingsKeys.historyEnabled.read(from: defaults)),
        ]
    }
}

/// The name the skeleton's coordinator creates. Kept so FlashApp needs no edit
/// for the brain provider to become real.
public typealias PlaceholderBrainSettings = BrainSettings
