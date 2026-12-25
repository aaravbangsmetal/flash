import AppKit
import Foundation
import Observation
import Shared

/// Editable behaviour settings. Every stored property writes straight through
/// to its `SettingsKeys` key, so Settings, the coordinator and the core read
/// the same value.
@MainActor
@Observable
public final class SettingsModel {
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let onChange: @MainActor () -> Void

    public var startKey: StartKey {
        didSet { persist(SettingsKeys.startKey, startKey) }
    }
    public var launchAtLogin: Bool {
        didSet { persist(SettingsKeys.launchAtLogin, launchAtLogin) }
    }
    public var sessionTimeout: Int {
        didSet { persist(SettingsKeys.sessionTimeout, sessionTimeout) }
    }

    public var speechToText: SpeechToText {
        didSet { persist(SettingsKeys.speechToText, speechToText) }
    }
    public var voiceIdentifier: String {
        didSet { persist(SettingsKeys.voiceIdentifier, voiceIdentifier) }
    }
    public var speakAnswers: Bool {
        didSet { persist(SettingsKeys.speakAnswers, speakAnswers) }
    }
    public var interrupting: Bool {
        didSet { persist(SettingsKeys.interrupting, interrupting) }
    }

    public var answerWith: AnswerWith {
        didSet { persist(SettingsKeys.answerWith, answerWith) }
    }
    public var cursorSize: CursorSize {
        didSet { persist(SettingsKeys.cursorSize, cursorSize) }
    }
    public var textSize: TextSize {
        didSet { persist(SettingsKeys.textSize, textSize) }
    }
    public var notchAnimation: Bool {
        didSet { persist(SettingsKeys.notchAnimation, notchAnimation) }
    }

    public var controlMode: ControlMode {
        didSet { persist(SettingsKeys.controlMode, controlMode) }
    }
    public var blockedApps: [String] {
        didSet { persist(SettingsKeys.blockedApps, blockedApps) }
    }

    public var historyEnabled: Bool {
        didSet { persist(SettingsKeys.historyEnabled, historyEnabled) }
    }

    public init(defaults: UserDefaults = .standard, onChange: @escaping @MainActor () -> Void = {}) {
        self.defaults = defaults
        self.onChange = onChange
        self.startKey = SettingsKeys.startKey.read(from: defaults)
        self.launchAtLogin = SettingsKeys.launchAtLogin.read(from: defaults)
        self.sessionTimeout = SettingsKeys.sessionTimeout.read(from: defaults)
        self.speechToText = SettingsKeys.speechToText.read(from: defaults)
        self.voiceIdentifier = SettingsKeys.voiceIdentifier.read(from: defaults)
        self.speakAnswers = SettingsKeys.speakAnswers.read(from: defaults)
        self.interrupting = SettingsKeys.interrupting.read(from: defaults)
        self.answerWith = SettingsKeys.answerWith.read(from: defaults)
        self.cursorSize = SettingsKeys.cursorSize.read(from: defaults)
        self.textSize = SettingsKeys.textSize.read(from: defaults)
        self.notchAnimation = SettingsKeys.notchAnimation.read(from: defaults)
        self.controlMode = SettingsKeys.controlMode.read(from: defaults)
        self.blockedApps = SettingsKeys.blockedApps.read(from: defaults)
        self.historyEnabled = SettingsKeys.historyEnabled.read(from: defaults)
    }

    /// Seconds without speech before a session ends; zero turns timeout off.
    public var sessionTimeoutEnabled: Bool {
        get { sessionTimeout > 0 }
        set {
            if newValue {
                if sessionTimeout <= 0 {
                    sessionTimeout = SettingsKeys.sessionTimeout.defaultValue
                }
            } else {
                sessionTimeout = 0
            }
        }
    }

    public var sessionTimeoutMinutes: Int {
        get { max(1, sessionTimeout / 60) }
        set { sessionTimeout = min(max(1, newValue), 60) * 60 }
    }

    public func addBlockedApps(_ identifiers: [String]) {
        blockedApps = BlockedApps.adding(identifiers, to: blockedApps)
    }

    public func removeBlockedApp(_ identifier: String) {
        blockedApps = BlockedApps.removing(identifier, from: blockedApps)
    }

    private func persist<T: Sendable>(_ key: SettingKey<T>, _ value: T) {
        key.write(value, to: defaults)
        onChange()
    }
}

/// Pure list edits for the Control section's blocked apps.
public enum BlockedApps {
    public static func adding(_ identifiers: [String], to existing: [String]) -> [String] {
        var result = existing
        var seen = Set(existing)
        for raw in identifiers {
            let identifier = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !identifier.isEmpty, seen.insert(identifier).inserted else { continue }
            result.append(identifier)
        }
        return result
    }

    public static func removing(_ identifier: String, from existing: [String]) -> [String] {
        existing.filter { $0 != identifier }
    }

    /// The app's name from the system when it's installed, or the stored value
    /// when the user-blocked app is no longer installed or was stored by name.
    @MainActor
    public static func displayName(for identifier: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
              let bundle = Bundle(url: url)
        else {
            return identifier
        }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
        return name ?? identifier
    }
}
