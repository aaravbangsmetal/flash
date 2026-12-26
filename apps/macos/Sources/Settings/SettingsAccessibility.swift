import Foundation
import Shared

/// VoiceOver labels, values, hints and announcements for every Settings page
/// and the permission rows shared with onboarding. Pure strings, so the checks
/// verify that every control has an unambiguous name.
public enum SettingsAccessibility {
    // MARK: Permissions

    /// One row's name: the permission and what it is for.
    public static func permissionLabel(_ kind: PermissionKind) -> String {
        "\(kind.title). \(kind.purpose)"
    }

    /// The row's status is always text, never colour alone.
    public static func permissionStatus(_ state: PermissionState) -> String {
        state.label
    }

    /// The action button names its permission, so four rows never read the
    /// same "Open Settings…" or "Allow…" to VoiceOver and Voice Control.
    public static func permissionActionLabel(
        kind: PermissionKind,
        state: PermissionState
    ) -> String {
        state == .notDetermined
            ? "Allow \(kind.title)"
            : "Open \(kind.title) settings"
    }

    public static func permissionActionHint(
        kind: PermissionKind,
        state: PermissionState
    ) -> String {
        state == .notDetermined
            ? "Shows the macOS prompt for \(kind.title)."
            : "Opens System Settings at the \(kind.title) page."
    }

    // MARK: Voice

    public static let speechToTextKey = "Speech-to-text API key"
    public static let saveSpeechToTextKey = "Save speech-to-text key"
    public static let removeSpeechToTextKey = "Remove speech-to-text key"
    public static let speechToTextBaseURL = "Speech-to-text base URL"
    public static let speechToTextModel = "Speech-to-text model"
    public static let providerVoiceKey = "Provider voice API key"
    public static let saveProviderVoiceKey = "Save provider voice key"
    public static let removeProviderVoiceKey = "Remove provider voice key"
    public static let providerVoiceBaseURL = "Provider voice base URL"
    public static let providerVoiceModel = "Provider voice model"
    public static let providerVoiceID = "Provider voice id"
    public static let saveKeyHint = "Stores the key in your login Keychain."
    public static let removeKeyHint = "Removes the key from your login Keychain."
    public static let keychainSaved = "Saved in Keychain"

    // MARK: Brains

    public static let testConnectionLabel = "Test connection"
    public static let testingConnectionLabel = "Testing connection"
    public static let testConnectionHint = "Checks the provider and lists the models it offers."

    /// The connection line's text.
    public static func connectionStatus(_ connection: BrainSetupModel.Connection) -> String {
        switch connection {
        case .idle: return "Test the key to list the models this provider offers."
        case .testing: return "Checking the key with the provider…"
        case .connected(let count):
            return count == 0
                ? "Connected, but the provider listed no models."
                : "Connected — \(count) model\(count == 1 ? "" : "s") available."
        case .failed(let message):
            return message
        }
    }

    /// Spoken when a test finishes; nil while idle or testing.
    public static func connectionAnnouncement(
        _ connection: BrainSetupModel.Connection
    ) -> String? {
        switch connection {
        case .idle, .testing: return nil
        case .connected(let count):
            return count == 0
                ? "Connected. The provider listed no models."
                : "Connected. \(count) model\(count == 1 ? "" : "s") available."
        case .failed(let message):
            return "Connection failed. \(message)"
        }
    }

    // MARK: Look

    public static func onScreenTextOption(_ size: TextSize) -> String {
        switch size {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .extraLarge: "Extra large"
        }
    }

    // MARK: General

    public static let startKeyOption = "Control and Option"
    public static let sessionTimeoutLabel = "Minutes without speech"

    public static func minutesValue(_ minutes: Int) -> String {
        minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }

    public static func launchAtLoginFailure(_ message: String) -> String {
        "Launch at login failed. \(message)"
    }

    // MARK: Control

    public static func removeBlockedAppLabel(_ name: String) -> String {
        "Remove \(name) from blocked apps"
    }

    public static let addBlockedAppHint = "Choose apps Flash must never touch."

    // MARK: Privacy

    public static let clearHistoryHint = "Asks before removing saved history from this Mac."
    public static let historyCleared = "History cleared."

    // MARK: About

    public static let checkForUpdatesHint = "Checks for an update to Flash."
    public static let linkHint = "Opens in your web browser."
}
