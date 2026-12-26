import Foundation

/// A typed `UserDefaults` key with its default value. Every setting Flash
/// stores lives here so the Settings window, the coordinator and the core
/// read the same key and the same default.
public struct SettingKey<Value: Sendable>: Sendable {
    public let name: String
    public let defaultValue: Value
    private let readValue: @Sendable (UserDefaults) -> Value?
    private let writeValue: @Sendable (UserDefaults, Value) -> Void

    public func read(from defaults: UserDefaults = .standard) -> Value {
        readValue(defaults) ?? defaultValue
    }

    public func write(_ value: Value, to defaults: UserDefaults = .standard) {
        writeValue(defaults, value)
    }

    public func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: name)
    }
}

public extension SettingKey where Value == Bool {
    init(_ name: String, default defaultValue: Bool) {
        self.name = name
        self.defaultValue = defaultValue
        readValue = { $0.object(forKey: name) as? Bool }
        writeValue = { defaults, value in defaults.set(value, forKey: name) }
    }
}

public extension SettingKey where Value == Int {
    init(_ name: String, default defaultValue: Int) {
        self.name = name
        self.defaultValue = defaultValue
        readValue = { $0.object(forKey: name) as? Int }
        writeValue = { defaults, value in defaults.set(value, forKey: name) }
    }
}

public extension SettingKey where Value == String {
    init(_ name: String, default defaultValue: String) {
        self.name = name
        self.defaultValue = defaultValue
        readValue = { $0.object(forKey: name) as? String }
        writeValue = { defaults, value in defaults.set(value, forKey: name) }
    }
}

public extension SettingKey where Value == [String] {
    init(_ name: String, default defaultValue: [String]) {
        self.name = name
        self.defaultValue = defaultValue
        readValue = { $0.stringArray(forKey: name) }
        writeValue = { defaults, value in defaults.set(value, forKey: name) }
    }
}

public extension SettingKey where Value: RawRepresentable, Value.RawValue == String {
    init(_ name: String, default defaultValue: Value) {
        self.name = name
        self.defaultValue = defaultValue
        readValue = { defaults in
            defaults.object(forKey: name).flatMap { raw in
                (raw as? String).flatMap(Value.init(rawValue:))
            }
        }
        writeValue = { defaults, value in
            defaults.set(value.rawValue as String, forKey: name)
        }
    }
}

public enum AnswerWith: String, CaseIterable, Codable, Sendable {
    case voice
    case screen
    case both
}

public enum ControlMode: String, CaseIterable, Codable, Sendable {
    case background
    case takeover
}

public enum CursorSize: String, CaseIterable, Codable, Sendable {
    case small = "s"
    case medium = "m"
    case large = "l"
}

public enum TextSize: String, CaseIterable, Codable, Sendable {
    case small = "s"
    case medium = "m"
    case large = "l"
    case extraLarge = "xl"
}

public enum SpeechToText: String, CaseIterable, Codable, Sendable {
    case onDevice
    case cloud
    case local
}

/// Where Flash's spoken answers come from: the Mac's system voices, or a
/// cloud voice provider through the core.
public enum VoiceSource: String, CaseIterable, Codable, Sendable {
    case system
    case provider
}

/// Keychain accounts for the two cloud speech directions (docs/protocol.md ›
/// Speech). One key per direction, never stored on disk outside the Keychain.
public enum SpeechSecrets {
    public static let transcribe = "speech.transcribe"
    public static let synthesize = "speech.synthesize"
}

public enum StartKey: String, CaseIterable, Codable, Sendable {
    case controlOption
}

/// Every setting in docs/design.md › Settings and docs/behaviour.md.
public enum SettingsKeys {
    private static let prefix = "flash."

    // General
    public static let startKey = SettingKey<StartKey>(
        "\(prefix)startKey",
        default: .controlOption
    )
    public static let launchAtLogin = SettingKey<Bool>("\(prefix)launchAtLogin", default: false)
    /// Seconds without speech before the session ends; zero turns timeout off.
    public static let sessionTimeout = SettingKey<Int>("\(prefix)sessionTimeout", default: 300)

    // Brains. Keys live in the Keychain; the base URL and model picks live here.
    public static let defaultBrainKind = SettingKey<BrainKind>(
        "\(prefix)defaultBrainKind",
        default: .openaiCompatible
    )
    public static let baseURL = SettingKey<String>("\(prefix)baseURL", default: "")
    public static let fastModel = SettingKey<String>("\(prefix)fastModel", default: "")
    public static let smartModel = SettingKey<String>("\(prefix)smartModel", default: "")

    // Voice
    public static let speechToText = SettingKey<SpeechToText>(
        "\(prefix)speechToText",
        default: .onDevice
    )
    public static let voiceIdentifier = SettingKey<String>("\(prefix)voiceIdentifier", default: "")
    public static let speakAnswers = SettingKey<Bool>("\(prefix)speakAnswers", default: true)
    public static let interrupting = SettingKey<Bool>("\(prefix)interrupting", default: true)
    /// Cloud speech-to-text provider (P2.8). Its key is in the Keychain under
    /// `SpeechSecrets.transcribe`; model and base URL are free text from the
    /// user's provider, never a built-in list.
    public static let speechCloudBaseURL = SettingKey<String>("\(prefix)speechCloudBaseURL", default: "")
    public static let speechCloudModel = SettingKey<String>("\(prefix)speechCloudModel", default: "")
    /// Cloud voice provider (P2.8). Its key is in the Keychain under
    /// `SpeechSecrets.synthesize`.
    public static let voiceSource = SettingKey<VoiceSource>("\(prefix)voiceSource", default: .system)
    public static let providerVoiceBaseURL = SettingKey<String>("\(prefix)providerVoiceBaseURL", default: "")
    public static let providerVoiceModel = SettingKey<String>("\(prefix)providerVoiceModel", default: "")
    public static let providerVoice = SettingKey<String>("\(prefix)providerVoice", default: "")
    /// Gemini Live's optional low-rate screen frame feed (docs/protocol.md ›
    /// Screen frames for live engines).
    public static let liveScreenFrames = SettingKey<Bool>("\(prefix)liveScreenFrames", default: false)

    // Look
    public static let answerWith = SettingKey<AnswerWith>(
        "\(prefix)answerWith",
        default: .both
    )
    public static let cursorSize = SettingKey<CursorSize>("\(prefix)cursorSize", default: .medium)
    public static let textSize = SettingKey<TextSize>("\(prefix)textSize", default: .medium)
    public static let notchAnimation = SettingKey<Bool>("\(prefix)notchAnimation", default: true)

    // Control
    public static let controlMode = SettingKey<ControlMode>(
        "\(prefix)controlMode",
        default: .background
    )
    /// Apps Flash must never touch, as names or bundle identifiers.
    public static let blockedApps = SettingKey<[String]>("\(prefix)blockedApps", default: [])

    // Privacy
    public static let historyEnabled = SettingKey<Bool>("\(prefix)historyEnabled", default: true)

    // Permissions
    /// Permissions Flash has already shown the system prompt for. macOS has
    /// no "not asked yet" state for Accessibility or Screen Recording, so
    /// this tells a first request (which adds Flash to the System Settings
    /// list) from a later one (which opens System Settings).
    public static let permissionsPrompted = SettingKey<[String]>(
        "\(prefix)permissionsPrompted",
        default: []
    )

    // First launch
    public static let onboardingCompleted = SettingKey<Bool>(
        "\(prefix)onboardingCompleted",
        default: false
    )
}
