import Foundation
import Shared

/// One cloud provider as Settings › Voice asks for it. Nil means "use the
/// provider's documented default".
public struct SpeechProviderChoice: Equatable, Sendable {
    public var baseURL: String?
    public var model: String?
    public var voice: String?
    public var apiKey: String?

    public init(baseURL: String? = nil, model: String? = nil, voice: String? = nil, apiKey: String? = nil) {
        self.baseURL = baseURL
        self.model = model
        self.voice = voice
        self.apiKey = apiKey
    }

    public var debugDescription: String {
        let key = apiKey == nil ? "nil" : "<redacted>"
        return "SpeechProviderChoice(baseURL: \(baseURL ?? "nil"), model: \(model ?? "nil"), voice: \(voice ?? "nil"), apiKey: \(key))"
    }
}

extension SpeechProviderChoice: CustomDebugStringConvertible {}

/// Turns the Voice settings and Keychain keys into the providers that travel
/// in `config.speech`. Pure: on-device Apple speech and system voices send
/// nothing, and every string is trimmed so blank fields become defaults.
public struct SpeechSelection {
    public static func resolve(
        speechToText: SpeechToText,
        voiceSource: VoiceSource,
        cloudBaseURL: String,
        cloudModel: String,
        cloudKey: String?,
        providerBaseURL: String,
        providerModel: String,
        providerVoice: String,
        providerKey: String?
    ) -> SpeechSelection {
        var selection = SpeechSelection()
        if speechToText == .cloud {
            selection.transcribe = SpeechProviderChoice(
                baseURL: trimmed(cloudBaseURL),
                model: trimmed(cloudModel),
                apiKey: trimmed(cloudKey)
            )
        }
        if voiceSource == .provider {
            selection.synthesize = SpeechProviderChoice(
                baseURL: trimmed(providerBaseURL),
                model: trimmed(providerModel),
                voice: trimmed(providerVoice),
                apiKey: trimmed(providerKey)
            )
        }
        return selection
    }

    public var transcribe: SpeechProviderChoice?
    public var synthesize: SpeechProviderChoice?

    public init(transcribe: SpeechProviderChoice? = nil, synthesize: SpeechProviderChoice? = nil) {
        self.transcribe = transcribe
        self.synthesize = synthesize
    }

    private static func trimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

extension SpeechSelection: CustomDebugStringConvertible {
    public var debugDescription: String {
        "SpeechSelection(transcribe: \(transcribe?.debugDescription ?? "nil"), synthesize: \(synthesize?.debugDescription ?? "nil"))"
    }
}
