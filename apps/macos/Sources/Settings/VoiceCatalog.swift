import AVFoundation
import Foundation

/// One system voice, read from the user's Mac (never a fixed list).
public struct VoiceOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let language: String

    public init(id: String, name: String, language: String) {
        self.id = id
        self.name = name
        self.language = language
    }

    public var displayName: String {
        language.isEmpty ? name : "\(name) — \(language)"
    }
}

public enum VoiceOptions {
    /// Keeps the picker honest when a saved voice is no longer installed.
    public static func withCurrent(_ identifier: String, in voices: [VoiceOption]) -> [VoiceOption] {
        guard !identifier.isEmpty, !voices.contains(where: { $0.id == identifier }) else {
            return voices
        }
        return [VoiceOption(id: identifier, name: "Saved voice", language: "not installed")] + voices
    }
}

@MainActor
public protocol VoiceCatalog {
    func voices() -> [VoiceOption]
}

@MainActor
public struct SystemVoiceCatalog: VoiceCatalog {
    public init() {}

    public func voices() -> [VoiceOption] {
        AVSpeechSynthesisVoice.speechVoices().map { voice in
            let language = Locale(identifier: voice.language)
                .localizedString(forIdentifier: voice.language) ?? voice.language
            return VoiceOption(id: voice.identifier, name: voice.name, language: language)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
